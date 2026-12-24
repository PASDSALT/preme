defmodule Preme.ConditionGrammarGridTest do
  @moduledoc """
  Comparison grid crossing representative condition phrases across all ten
  condition positions in `Preme.Templates.Slots` and `Preme.Templates.Matcher`.

  Exercises:
    * dynamic position discovery (a new condition slot or template position
      without grid coverage fails the suite),
    * slot regex capture + `Slots.parse_value/3`,
    * exact IR and referent assertions,
    * `Preme.IR.Validator.validate_cond_expr/4`,
      `Preme.IR.TriggerReferences.validate_trigger_referents/3`, and
      `Preme.Templates.Decoder.Expressions.decode_cond_ir/1`,
    * end-to-end `Preme.Templates.Matcher.all_matches/3` on real carrier
      sentences (requiring unique matches for successes and verifying competing
      template ownership for `:owned_by_other_template` refusals),
    * context-dependent refusals (missing context, `"another"` on spells and
      after prior targets, trailing `" if it was kicked."` target rules,
      compound `"and"` / `", then"` trailing `"if"`, source vs triggering object,
      capitalization, negation, and punctuation).
  """

  use ExUnit.Case, async: true

  alias Preme.IR.TriggerReferences
  alias Preme.IR.Validator
  alias Preme.Templates
  alias Preme.Templates.ConditionGrammar
  alias Preme.Templates.Decoder.Expressions
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Slots

  @covered_positions [
    :if_condition,
    :while_condition,
    :self_dies_condition,
    :static_condition,
    :self_condition,
    :self_as_long_as_condition,
    :activation_condition,
    :unless_condition,
    :opponent_hand_condition,
    :sentence_if_condition
  ]

  defp position_specs do
    %{
      if_condition: %{
        prefix: "if ",
        carrier: fn raw -> "When {SELF} enters, #{raw}, draw a card." end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.trigger_event_refs(:enters_battlefield),
        spell_card?: false
      },
      while_condition: %{
        prefix: "",
        carrier: fn raw -> "Whenever {SELF} attacks while #{raw}, draw a card." end,
        extract_cond: fn %{condition: nil, trigger_condition: tc} -> tc end,
        trigger_refs: TriggerReferences.trigger_event_refs(:attacks),
        spell_card?: false
      },
      self_dies_condition: %{
        prefix: "if ",
        carrier: fn raw -> "When {SELF} dies, #{raw}, draw a card." end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.trigger_event_refs(:dies),
        spell_card?: false
      },
      static_condition: %{
        prefix: "",
        carrier: fn raw -> "{SELF} gets +1/+1 as long as #{raw}." end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      },
      self_condition: %{
        prefix: "",
        carrier: fn raw ->
          "As long as {SELF} #{raw}, it has flying and is an Angel in addition to its other types."
        end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      },
      self_as_long_as_condition: %{
        prefix: "",
        carrier: fn raw -> "{SELF} has flying as long as #{raw}." end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      },
      activation_condition: %{
        prefix: "",
        carrier: fn raw -> "{T}: Draw a card. Activate only if #{raw}." end,
        extract_cond: fn ab -> ab.activation_condition end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      },
      unless_condition: %{
        prefix: "",
        carrier: fn raw -> "{SELF} enters tapped unless #{raw}." end,
        extract_cond: fn %{condition: {:not, inner}} -> inner end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      },
      opponent_hand_condition: %{
        prefix: "if ",
        carrier: fn raw -> "At the beginning of each opponent's upkeep, #{raw}, draw a card." end,
        extract_cond: fn ab -> ab.condition end,
        trigger_refs: TriggerReferences.trigger_event_refs({:step_begins, :upkeep}),
        spell_card?: false
      },
      sentence_if_condition: %{
        prefix: "If ",
        carrier: fn raw -> "{T}: #{raw}, draw a card." end,
        extract_cond: fn %{effect: {:if, cond_expr, _, _}} -> cond_expr end,
        trigger_refs: TriggerReferences.none(),
        spell_card?: false
      }
    }
  end

  # Canonical phrase rows covering every distinct condition parser family across
  # all 10 positions.
  #
  # Each row defines:
  #   * `phrase` — bare condition text (position prefix applied per `@position_specs`)
  #   * `family` — semantic family label
  #   * `referents` — expected referents when accepted (overrideable per position)
  #   * `accepts` — map of `position => expected_ir` (or `{expected_ir, opts}`)
  #   * `refusals` — map of `position => reason_class` (or `{reason_class, opts}`)
  #     where `reason_class` is one of:
  #       - `:forbidden_reference`
  #       - `:owned_by_other_template`
  #       - `:not_yet_supported`
  #       - `:invalid_syntax_or_domain`
  #   * `default_refusal` — reason class for all positions not listed in `accepts`/`refusals`
  defp phrase_grid do
    [
      # --- 1. Turn-action / game-state flags ---
      %{
        phrase: "you attacked this turn",
        family: :turn_flag,
        referents: [],
        accepts: %{
          if_condition: {:attacked_this_turn, :controller},
          activation_condition: {:attacked_this_turn, :controller},
          unless_condition: {:attacked_this_turn, :controller},
          sentence_if_condition: {:attacked_this_turn, :controller}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "a creature died this turn",
        family: :death_flag,
        referents: [],
        accepts: %{
          if_condition: :creature_died_this_turn,
          activation_condition: :creature_died_this_turn,
          sentence_if_condition: :creature_died_this_turn
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "a permanent left the battlefield under your control this turn",
        family: :revolt_flag,
        referents: [],
        accepts: %{
          if_condition: :permanent_left_under_your_control
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent lost life this turn",
        family: :opponent_life_loss,
        referents: [],
        accepts: %{
          if_condition: {:lost_life_this_turn, :each_opponent},
          static_condition: {:lost_life_this_turn, :each_opponent},
          activation_condition: {:lost_life_this_turn, :each_opponent},
          sentence_if_condition: {:lost_life_this_turn, :each_opponent}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you've gained two or more life this turn",
        family: :life_gained,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :gte, {:life_gained_this_turn, :controller}, 2},
          sentence_if_condition: {:cmp, :gte, {:life_gained_this_turn, :controller}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },

      # --- 2. Control counts, negation, types, and subtypes ---
      %{
        phrase: "you control two or more lands",
        family: :control_count,
        referents: [],
        accepts: %{
          if_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}, 2},
          activation_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}, 2},
          sentence_if_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :land}, {:controller, :you}]}}}, 2}
        },
        refusals: %{
          static_condition:
            {:owned_by_other_template, owner: "static_singular_pt_as_long_as_n_lands"},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control three or more artifacts",
        family: :control_count,
        referents: [],
        accepts: %{
          if_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}, 3},
          activation_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}, 3},
          sentence_if_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}, 3}
        },
        refusals: %{
          static_condition:
            {:owned_by_other_template, owner: "static_singular_pt_as_long_as_n_artifacts"},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control two or more green creatures",
        family: :control_colored_count,
        referents: [],
        accepts: %{
          activation_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:color, :green}, {:controller, :you}]}}},
             2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control no creatures",
        family: :control_negation,
        referents: [],
        accepts: %{
          activation_condition:
            {:not,
             {:exists,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control an artifact",
        family: :control_singular_type,
        referents: [],
        accepts: %{
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :artifact}, {:controller, :you}]}}}
        },
        refusals: %{
          if_condition:
            {:owned_by_other_template, owner: "trigger_self_enters_if_control_artifact"},
          static_condition:
            {:owned_by_other_template,
             owner: "static_as_long_as_control_artifact_pt_keywords",
             owner_line: "As long as you control an artifact, {SELF} gets +1/+1 and has flying."},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control another artifact",
        family: :control_singular_other_type,
        referents: [:other],
        accepts: %{
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:other, :permanent, {:type, :artifact}, {:controller, :you}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a Goblin",
        family: :control_creature_subtype,
        referents: [],
        accepts: %{
          # Note P7 IR nuance: :if_condition omits :permanent on creature-subtype checks,
          # whereas :static_condition / :activation_condition / :sentence_if_condition include :permanent.
          if_condition:
            {:exists,
             {:objects_in, :battlefield, {:and, [{:subtype, "Goblin"}, {:controller, :you}]}}},
          static_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}},
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Goblin"}, {:controller, :you}]}}}
        },
        refusals: %{
          unless_condition:
            {:owned_by_other_template, owner: "self_enters_tapped_unless_subtype"},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control another Elf",
        family: :control_other_creature_subtype,
        referents: [:other],
        accepts: %{
          if_condition:
            {:exists,
             {:objects_in, :battlefield, {:and, [:other, {:subtype, "Elf"}, {:controller, :you}]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:other, :permanent, {:subtype, "Elf"}, {:controller, :you}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a Swamp",
        family: :control_basic_land_subtype,
        referents: [],
        accepts: %{
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Swamp"}, {:controller, :you}]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:subtype, "Swamp"}, {:controller, :you}]}}}
        },
        refusals: %{
          # Sedge Sliver protection: static_condition restricts subtype checks to creature types
          # so static_singular_pt_as_long_as_control_basic_land_type uniquely owns basic lands.
          static_condition:
            {:owned_by_other_template,
             owner: "static_singular_pt_as_long_as_control_basic_land_type",
             error: {:unknown_creature_type_in_condition, "Swamp"}},
          unless_condition:
            {:owned_by_other_template, owner: "self_enters_tapped_unless_subtype"},
          if_condition:
            {:not_yet_supported, error: {:unknown_creature_type_in_condition, "Swamp"}},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a Time Lord creature or a Goblin creature",
        family: :control_disjunction_subtype_type,
        referents: [],
        accepts: %{
          activation_condition:
            {:or,
             [
               {:exists,
                {:objects_in, :battlefield,
                 {:and,
                  [:permanent, {:type, :creature}, {:subtype, "Time Lord"}, {:controller, :you}]}}},
               {:exists,
                {:objects_in, :battlefield,
                 {:and,
                  [:permanent, {:type, :creature}, {:subtype, "Goblin"}, {:controller, :you}]}}}
             ]}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a Swamp creature",
        family: :near_miss_uncorrelated_subtype,
        referents: [],
        accepts: %{},
        refusals: %{},
        default_refusal: :invalid_syntax_or_domain
      },
      %{
        phrase: "you control a BogusType",
        family: :near_miss_unknown_subtype,
        referents: [],
        accepts: %{},
        refusals: %{
          if_condition:
            {:invalid_syntax_or_domain, error: {:unknown_creature_type_in_condition, "BogusType"}},
          static_condition:
            {:invalid_syntax_or_domain, error: {:unknown_creature_type_in_condition, "BogusType"}},
          sentence_if_condition:
            {:invalid_syntax_or_domain,
             error: {:unknown_permanent_subtype_in_condition, "BogusType"}}
        },
        default_refusal: :invalid_syntax_or_domain
      },

      # --- 3. Power, total power, battlefield & graveyard counts ---
      %{
        phrase: "you control a creature with power 4 or greater",
        family: :ferocious_digits,
        referents: [],
        accepts: %{
          if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
          while_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a creature with power four or greater",
        family: :ferocious_word_number,
        referents: [],
        accepts: %{
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control another creature with power 4 or greater",
        family: :ferocious_other,
        referents: [:other],
        accepts: %{
          if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:stat_cmp, :power, :gte, 4}
               ]}}},
          sentence_if_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and,
               [
                 :other,
                 :permanent,
                 {:type, :creature},
                 {:controller, :you},
                 {:stat_cmp, :power, :gte, 4}
               ]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "creatures you control have total power 8 or greater",
        family: :total_power_digits,
        referents: [],
        accepts: %{
          if_condition:
            {:cmp, :gte,
             {:sum_stat, :power,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 8},
          activation_condition:
            {:cmp, :gte,
             {:sum_stat, :power,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 8},
          sentence_if_condition:
            {:cmp, :gte,
             {:sum_stat, :power,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 8}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "creatures you control have total power eight or greater",
        family: :total_power_word_number,
        referents: [],
        accepts: %{
          activation_condition:
            {:cmp, :gte,
             {:sum_stat, :power,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 8},
          sentence_if_condition:
            {:cmp, :gte,
             {:sum_stat, :power,
              {:objects_in, :battlefield,
               {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, 8}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "there are seven or more cards in your graveyard",
        family: :graveyard_count,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, 7},
          static_condition: {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, 7},
          activation_condition: {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, 7},
          sentence_if_condition: {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, 7}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "there are two or more instant and/or sorcery cards in your graveyard",
        family: :graveyard_instant_sorcery_count,
        referents: [],
        accepts: %{
          static_condition:
            {:cmp, :gte,
             {:count,
              {:objects_in, :your_graveyard,
               {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "there are 3 or more creatures on the battlefield",
        family: :battlefield_creature_count,
        referents: [],
        accepts: %{
          if_condition:
            {:cmp, :gte,
             {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}}, 3},
          sentence_if_condition:
            {:cmp, :gte,
             {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}}, 3}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },

      # --- 4. Hand and exile checks ---
      %{
        phrase: "you have no cards in hand",
        family: :hand_negation,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
          static_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
          activation_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
          sentence_if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has no cards in hand",
        family: :opponent_hand_empty,
        referents: [],
        accepts: %{
          if_condition: :any_opponent_has_no_cards_in_hand,
          static_condition: :any_opponent_has_no_cards_in_hand,
          activation_condition: :any_opponent_has_no_cards_in_hand,
          sentence_if_condition: :any_opponent_has_no_cards_in_hand
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have a card in hand",
        family: :hand_nonempty,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1},
          static_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1},
          activation_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1},
          sentence_if_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have two or more cards in hand",
        family: :hand_count_gte,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 2},
          static_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 2},
          activation_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 2},
          sentence_if_condition: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have 2 or fewer cards in hand",
        family: :hand_count_lte,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :lte, {:count, {:objects_in, :your_hand, :card}}, 2},
          static_condition: {:cmp, :lte, {:count, {:objects_in, :your_hand, :card}}, 2},
          activation_condition: {:cmp, :lte, {:count, {:objects_in, :your_hand, :card}}, 2},
          sentence_if_condition: {:cmp, :lte, {:count, {:objects_in, :your_hand, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have exactly two cards in hand",
        family: :hand_count_eq_short,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          static_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          activation_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          sentence_if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have exactly two cards in your hand",
        family: :hand_count_eq,
        referents: [],
        accepts: %{
          if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          static_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          activation_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2},
          sentence_if_condition: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you own a card in exile",
        family: :exile_own,
        referents: [],
        accepts: %{
          if_condition: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}},
          static_condition: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}},
          activation_condition: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}},
          sentence_if_condition: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent owns a card in exile",
        family: :exile_opponent,
        referents: [],
        accepts: %{
          if_condition: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}},
          static_condition:
            {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}},
          activation_condition:
            {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}},
          sentence_if_condition:
            {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },

      # --- 5. Existential player conditions & overlap exclusions ---
      %{
        phrase: "a player has 10 or less life",
        family: :existential_life,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :any_player, {:life_cmp, :lte, 10}},
          static_condition: {:any_player_satisfies, :any_player, {:life_cmp, :lte, 10}},
          activation_condition: {:any_player_satisfies, :any_player, {:life_cmp, :lte, 10}},
          unless_condition: {:any_player_satisfies, :any_player, {:life_cmp, :lte, 10}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has 7 or more cards in their graveyard",
        family: :existential_gy,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent, {:zone_count_cmp, :graveyard, :gte, 7}},
          static_condition:
            {:any_player_satisfies, :opponent, {:zone_count_cmp, :graveyard, :gte, 7}},
          activation_condition:
            {:any_player_satisfies, :opponent, {:zone_count_cmp, :graveyard, :gte, 7}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent is poisoned",
        family: :existential_poison,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 1}},
          static_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 1}},
          activation_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 1}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent controls more lands than you",
        family: :existential_more_than_you,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}},
          static_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}},
          activation_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent controls a red permanent",
        family: :existential_opponent_color_overlap,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, {:color, :red}]}, :gte, 1}},
          activation_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, {:color, :red}]}, :gte, 1}}
        },
        refusals: %{
          # Explicit overlap exclusion protecting the dedicated whole-line static template!
          static_condition:
            {:owned_by_other_template, owner: "static_singular_pt_as_long_as_opponent_color_perm"},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent controls a multicolored permanent",
        family: :existential_opponent_multicolored,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, Preme.QualityPredicates.multicolored()]},
              :gte, 1}},
          static_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, Preme.QualityPredicates.multicolored()]},
              :gte, 1}},
          activation_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, Preme.QualityPredicates.multicolored()]},
              :gte, 1}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "a player has no cards in hand",
        family: :existential_player_no_cards,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :any_player, {:zone_count_cmp, :hand, :eq, 0}},
          static_condition:
            {:any_player_satisfies, :any_player, {:zone_count_cmp, :hand, :eq, 0}},
          activation_condition:
            {:any_player_satisfies, :any_player, {:zone_count_cmp, :hand, :eq, 0}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has 3 or more poison counters",
        family: :existential_poison_count,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 3}},
          static_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 3}},
          activation_condition:
            {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 3}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent discarded a card this turn",
        family: :existential_opponent_discarded,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :opponent, :discarded_card_this_turn},
          static_condition: {:any_player_satisfies, :opponent, :discarded_card_this_turn},
          activation_condition: {:any_player_satisfies, :opponent, :discarded_card_this_turn}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent was dealt damage this turn",
        family: :existential_opponent_damaged,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :opponent, :dealt_damage_this_turn},
          static_condition: {:any_player_satisfies, :opponent, :dealt_damage_this_turn},
          activation_condition: {:any_player_satisfies, :opponent, :dealt_damage_this_turn}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has more life than you",
        family: :existential_more_life,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :opponent, :more_life_than_controller},
          static_condition: {:any_player_satisfies, :opponent, :more_life_than_controller},
          activation_condition: {:any_player_satisfies, :opponent, :more_life_than_controller}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has more cards in hand than you",
        family: :existential_more_hand,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller},
          static_condition:
            {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller},
          activation_condition:
            {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent controls more creatures than you",
        family: :existential_more_creatures,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}},
          static_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}},
          activation_condition:
            {:any_player_satisfies, :opponent,
             {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent controls 3 or more artifacts",
        family: :existential_opponent_controls_count,
        referents: [],
        accepts: %{
          if_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, {:type, :artifact}]}, :gte, 3}},
          static_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, {:type, :artifact}]}, :gte, 3}},
          activation_condition:
            {:any_player_satisfies, :opponent,
             {:controls_count_cmp, {:and, [:permanent, {:type, :artifact}]}, :gte, 3}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "an opponent has 5 or less life",
        family: :existential_opponent_life,
        referents: [],
        accepts: %{
          if_condition: {:any_player_satisfies, :opponent, {:life_cmp, :lte, 5}},
          static_condition: {:any_player_satisfies, :opponent, {:life_cmp, :lte, 5}},
          activation_condition: {:any_player_satisfies, :opponent, {:life_cmp, :lte, 5}},
          unless_condition: {:any_player_satisfies, :opponent, {:life_cmp, :lte, 5}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },

      # --- 6. Life-total and any-player static conditions ---
      %{
        phrase: "your life total is greater than your starting life total",
        family: :static_life_gt_starting,
        referents: [],
        accepts: %{
          static_condition: {:cmp, :gt, {:life_total, :controller}, {:starting_life, :controller}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "your life total is at least 10 greater than your starting life total",
        family: :static_life_gte_starting_plus,
        referents: [],
        accepts: %{
          static_condition:
            {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, 10}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have at least 7 life more than your starting life total",
        family: :activation_life_more_than_starting,
        referents: [],
        accepts: %{
          activation_condition:
            {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, 7}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you have 30 or more life",
        family: :static_life_at_least,
        referents: [],
        accepts: %{
          static_condition: {:cmp, :gte, {:life_total, :controller}, 30}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "any player controls a green permanent",
        family: :any_player_colored_permanent,
        referents: [],
        accepts: %{
          static_condition:
            {:exists, {:objects_in, :battlefield, {:and, [:permanent, {:color, :green}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },

      # --- 7. Self-referencing, attached-object, kicked, target, LKI, and triggering-player references ---
      %{
        phrase: "{SELF} has three or more +1/+1 counters on it",
        family: :self_counters_plural,
        referents: [:self],
        accepts: %{
          static_condition: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3},
          activation_condition: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "there are two or more charge counters on {SELF}",
        family: :self_counters_existential_form,
        referents: [:self],
        accepts: %{
          activation_condition: {:cmp, :gte, {:object_stat, {:counters, "charge"}, :self}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "{SELF}'s power is 4 or greater",
        family: :self_stat_cmp,
        referents: [:self],
        accepts: %{
          activation_condition: {:cmp, :gte, {:object_stat, :power, :self}, 4}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "{SELF}'s toughness is 2 or less",
        family: :self_toughness_lte,
        referents: [:self],
        accepts: %{
          activation_condition: {:cmp, :lte, {:object_stat, :toughness, :self}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a nontoken creature",
        family: :control_nontoken_creature,
        referents: [],
        accepts: %{
          activation_condition:
            {:exists,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, :nontoken, {:controller, :you}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "you control a nonland permanent",
        family: :control_nonland_permanent,
        referents: [],
        accepts: %{
          activation_condition:
            {:exists,
             {:objects_in, :battlefield, {:and, [:nonland_permanent, {:controller, :you}]}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :not_yet_supported
      },
      %{
        phrase: "has a divinity counter on it",
        family: :self_predicate_singular_counter,
        referents: [:self],
        accepts: %{
          self_condition: {:cmp, :gte, {:object_stat, {:counters, "divinity"}, :self}, 1}
        },
        refusals: %{},
        default_refusal: :invalid_syntax_or_domain
      },
      %{
        phrase: "has three or more +1/+1 counters on it",
        family: :self_predicate_plural_counters,
        referents: [:self],
        accepts: %{
          self_condition: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3}
        },
        refusals: %{},
        default_refusal: :invalid_syntax_or_domain
      },
      %{
        phrase: "it's attacking",
        family: :self_as_long_as_attacking,
        referents: [:self],
        accepts: %{
          self_as_long_as_condition: {:matches, :self, :attacking}
        },
        refusals: %{
          if_condition: :forbidden_reference,
          while_condition: :forbidden_reference,
          self_dies_condition: :forbidden_reference,
          static_condition: :forbidden_reference,
          self_condition: :invalid_syntax_or_domain,
          activation_condition: :forbidden_reference,
          unless_condition: :forbidden_reference,
          opponent_hand_condition: :forbidden_reference,
          sentence_if_condition: :forbidden_reference
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "it has a divinity counter on it",
        family: :self_as_long_as_counter,
        referents: [:self],
        accepts: %{
          self_as_long_as_condition:
            {:cmp, :gte, {:object_stat, {:counters, "divinity"}, :self}, 1}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "it has three or more +1/+1 counters on it",
        family: :self_as_long_as_plural_counters,
        referents: [:self],
        accepts: %{
          self_as_long_as_condition: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "enchanted artifact is tapped",
        family: :attached_object_tapped,
        referents: [:enchanted_object],
        accepts: %{
          activation_condition: {:matches, :enchanted_object, :tapped}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "enchanted creature is untapped",
        family: :attached_object_state,
        referents: [:enchanted_object],
        accepts: %{
          activation_condition: {:matches, :enchanted_object, {:not, :tapped}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "it was kicked",
        family: :kicked_self_or_target,
        referents: [:kicker_self],
        accepts: %{
          if_condition: {:paid_cost?, :kicker}
        },
        refusals: %{
          # Owned by Matcher's "If {SELF} was kicked, ..." wrapper / clause templates.
          sentence_if_condition:
            {:owned_by_other_template,
             owner: "if_kicked:draw_card_singular",
             owner_line: "If {SELF} was kicked, draw a card.",
             spell_card?: true},
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "it targets a tapped creature",
        family: :spell_target_predicate,
        referents: [:targets],
        accepts: %{
          if_condition:
            {:with_opts, {:targets_match, {:and, [:permanent, {:type, :creature}, :tapped]}},
             carrier: fn raw -> "{SELF} costs {2} less to cast #{raw}." end}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "it wasn't a Demon",
        family: :self_dies_lki_negation,
        referents: [:self],
        accepts: %{
          self_dies_condition: {:not, {:lki_matches, :self, {:subtype, "Demon"}}}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "that player has no cards in hand",
        family: :triggering_player_hand_empty,
        referents: [:triggering_player],
        accepts: %{
          opponent_hand_condition:
            {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "that player has 2 or fewer cards in hand",
        family: :triggering_player_hand_lte,
        referents: [:triggering_player],
        accepts: %{
          opponent_hand_condition:
            {:cmp, :lte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      },
      %{
        phrase: "that player has two or more cards in hand",
        family: :triggering_player_hand_gte,
        referents: [:triggering_player],
        accepts: %{
          opponent_hand_condition:
            {:cmp, :gte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 2}
        },
        refusals: %{
          self_condition: :invalid_syntax_or_domain,
          self_as_long_as_condition: :invalid_syntax_or_domain
        },
        default_refusal: :forbidden_reference
      }
    ]
  end

  setup_all do
    lib = Templates.load!()

    slot_ctx = %{
      subjects: lib.subjects_by_domain,
      keywords: lib.keywords,
      subject_parts: lib.subject_parts
    }

    compiled_patterns =
      Map.new(@covered_positions, fn pos ->
        {:ok, compiled} = Slots.compile_pattern("{cond:#{pos}}", slot_ctx)
        {pos, compiled}
      end)

    %{lib: lib, slot_ctx: slot_ctx, compiled_patterns: compiled_patterns}
  end

  describe "position discovery exhaustiveness" do
    test "every condition slot in Slots.slot_types/0 and templates is covered by the grid", %{
      lib: lib
    } do
      discovered_slots =
        Slots.slot_types()
        |> Enum.filter(&(Atom.to_string(&1) |> String.ends_with?("_condition")))
        |> MapSet.new()

      template_cond_slots =
        for entries <- [lib.prefixes, lib.abilities, lib.clauses],
            entry <- entries,
            {name, type} <- Map.get(entry, :slots, []),
            name == "cond" or String.ends_with?(Atom.to_string(type), "_condition"),
            into: MapSet.new() do
          type
        end

      covered = MapSet.new(@covered_positions)

      assert discovered_slots == covered,
             "Condition slots in Slots.slot_types/0 drifted from grid coverage: " <>
               "missing=#{inspect(MapSet.difference(discovered_slots, covered))}, " <>
               "extra=#{inspect(MapSet.difference(covered, discovered_slots))}"

      assert MapSet.subset?(template_cond_slots, covered),
             "Template condition slots missing from grid coverage: " <>
               inspect(MapSet.difference(template_cond_slots, covered))

      assert MapSet.new(Map.keys(position_specs())) == covered

      assert MapSet.new(ConditionGrammar.positions()) == covered,
             "ConditionGrammar.positions/0 drifted from grid coverage"

      assert ConditionGrammar.positions() == @covered_positions
    end
  end

  describe "phrase × position comparison grid" do
    test "all 730 phrase × position cells match exact IR, referents, validator, and matcher contracts",
         %{lib: lib, slot_ctx: slot_ctx, compiled_patterns: compiled_patterns} do
      rows = phrase_grid()
      specs = position_specs()
      assert length(rows) == 73
      assert length(@covered_positions) == 10

      for row <- rows, pos <- @covered_positions do
        spec = Map.fetch!(specs, pos)
        raw = spec.prefix <> row.phrase

        case Map.fetch(row.accepts, pos) do
          {:ok, expected} ->
            {expected_ir, cell_opts} =
              case expected do
                {:with_opts, ir, opts} when is_list(opts) -> {ir, opts}
                ir -> {ir, []}
              end

            pattern = Map.fetch!(compiled_patterns, pos)

            assert Regex.match?(pattern.regex, raw),
                   "Slot :#{pos} regex rejected accepted phrase #{inspect(raw)} (family #{row.family})"

            assert {:ok, parsed_ir} = Slots.parse_value(pos, raw, slot_ctx),
                   "Slot :#{pos} parse_value rejected accepted phrase #{inspect(raw)}"

            assert parsed_ir == expected_ir,
                   "Slot :#{pos} IR mismatch for #{inspect(raw)}:\n  got:  #{inspect(parsed_ir)}\n  want: #{inspect(expected_ir)}"

            assert extract_referents(parsed_ir) == Enum.sort(row.referents),
                   "Slot :#{pos} referents mismatch for #{inspect(raw)}"

            assert :ok == Validator.validate_cond_expr(parsed_ir),
                   "Validator rejected IR #{inspect(parsed_ir)} from :#{pos} (#{inspect(raw)})"

            assert :ok ==
                     TriggerReferences.validate_trigger_referents(
                       parsed_ir,
                       spec.trigger_refs,
                       parsed_ir
                     ),
                   "TriggerReferences rejected IR #{inspect(parsed_ir)} in :#{pos}"

            carrier = Keyword.get(cell_opts, :carrier, spec.carrier)
            line = carrier.(raw)
            ab = norm_ability(line)
            matches = Matcher.all_matches(lib, ab, spell_card?: spec.spell_card?)

            assert [{compiled_ab, _meta}] = matches,
                   "Expected unique Matcher match for :#{pos} line #{inspect(line)}, got #{length(matches)} matches"

            assert spec.extract_cond.(compiled_ab) == expected_ir,
                   "Matcher compiled condition mismatch for :#{pos} line #{inspect(line)}"

          :error ->
            refusal = Map.get(row.refusals, pos, row.default_refusal)

            {reason_class, opts} =
              case refusal do
                {cls, o} when is_list(o) -> {cls, o}
                cls when is_atom(cls) -> {cls, []}
              end

            assert reason_class in [
                     :forbidden_reference,
                     :owned_by_other_template,
                     :not_yet_supported,
                     :invalid_syntax_or_domain
                   ]

            assert {:error, err_reason} = Slots.parse_value(pos, raw, slot_ctx),
                   "Slot :#{pos} unexpectedly accepted refused phrase #{inspect(raw)} (#{reason_class})"

            if expected_err = Keyword.get(opts, :error) do
              assert err_reason == expected_err,
                     "Slot :#{pos} error mismatch for #{inspect(raw)}: got #{inspect(err_reason)}, want #{inspect(expected_err)}"
            end

            case reason_class do
              :owned_by_other_template ->
                owner = Keyword.fetch!(opts, :owner)
                owner_line = Keyword.get(opts, :owner_line, spec.carrier.(raw))
                owner_spell? = Keyword.get(opts, :spell_card?, spec.spell_card?)

                matches =
                  Matcher.all_matches(lib, norm_ability(owner_line), spell_card?: owner_spell?)

                assert [{_compiled, meta}] = matches,
                       "Expected unique competing-template match for :#{pos} (#{inspect(owner_line)}), got #{length(matches)}"

                assert owner in meta.template_ids,
                       "Expected competing owner #{inspect(owner)} in #{inspect(meta.template_ids)} for #{inspect(owner_line)}"

              _ ->
                # Non-owned refusals must not compile via the carrier sentence either.
                if reason_class != :invalid_syntax_or_domain do
                  line = spec.carrier.(raw)

                  matches =
                    Matcher.all_matches(lib, norm_ability(line), spell_card?: spec.spell_card?)

                  assert matches == [],
                         "Carrier line #{inspect(line)} unexpectedly matched for refused (#{reason_class}) :#{pos}: #{inspect(Enum.map(matches, &elem(&1, 1).template_ids))}"
                end
            end
        end
      end
    end
  end

  describe "raw prefix, capitalization, punctuation, and malformed syntax refusals" do
    test "rejects wrong prefixes, wrong case, trailing punctuation, empty text, and zero counts",
         %{
           slot_ctx: slot_ctx
         } do
      malformed_by_position = [
        {:if_condition, "If you attacked this turn"},
        {:if_condition, "you attacked this turn"},
        {:if_condition, "if you attacked this turn."},
        {:if_condition, "if you attacked this turn,"},
        {:if_condition, "if you control 0 or more lands"},
        {:if_condition, ""},
        {:sentence_if_condition, "if you attacked this turn"},
        {:sentence_if_condition, "you attacked this turn"},
        {:sentence_if_condition, "If you attacked this turn."},
        {:sentence_if_condition, "If {SELF} was kicked"},
        {:sentence_if_condition, "If it was kicked"},
        {:sentence_if_condition, "If you control 0 or more creatures"},
        {:while_condition, "if you control a creature with power 4 or greater"},
        {:while_condition, "you control a creature with power 0 or greater"},
        {:while_condition, "you control a creature with power 4 or greater."},
        {:self_dies_condition, "If it wasn't a Demon"},
        {:self_dies_condition, "it wasn't a Demon"},
        {:self_dies_condition, "if it wasn't a Demon."},
        {:self_dies_condition, "if it wasn't a BogusType"},
        {:static_condition, "if you have no cards in hand"},
        {:static_condition, "you have no cards in hand."},
        {:static_condition, "you have 0 or more life"},
        {:self_condition, "{SELF} has a divinity counter on it"},
        {:self_condition, "has a 123 counter on it"},
        {:self_condition, "has a Bogus counter on it"},
        {:self_condition, "has a divinity counter on it."},
        {:self_as_long_as_condition, "has a divinity counter on it"},
        {:self_as_long_as_condition, "it's attacking."},
        {:activation_condition, "if you attacked this turn"},
        {:activation_condition, "you attacked this turn."},
        {:activation_condition, "you control 0 or more artifacts"},
        {:activation_condition, "enchanted player is tapped"},
        {:unless_condition, "if you attacked this turn"},
        {:unless_condition, "you attacked this turn."},
        {:unless_condition, "a player has 0 or less life"},
        {:opponent_hand_condition, "If that player has no cards in hand"},
        {:opponent_hand_condition, "that player has no cards in hand"},
        {:opponent_hand_condition, "if that player has no cards in hand."}
      ]

      for {pos, bad_raw} <- malformed_by_position do
        assert {:error, _} = Slots.parse_value(pos, bad_raw, slot_ctx),
               "Expected :#{pos} to reject malformed raw #{inspect(bad_raw)}"
      end
    end
  end

  describe "context-dependent Matcher and Validator boundaries" do
    test "sentence_if_condition forbids 'another' without permanent self context or after prior targets",
         %{lib: lib} do
      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("If you control another artifact, draw a card."),
                 spell_card?: true
               )

      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("{T}: If you control another artifact, draw a card."),
                 spell_card?: false,
                 forbid_self_other?: true
               )

      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "When {SELF} enters, target player gains 1 life. If you control another artifact, draw a card."
                 ),
                 spell_card?: false
               )

      assert [
               {%{
                  effect:
                    {:if, {:exists, {:objects_in, :battlefield, {:and, [:other | _]}}}, _, nil}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability("{T}: If you control another artifact, draw a card."),
                 spell_card?: false
               )
    end

    test "trailing ' if it was kicked.' binds target slot for kickable target, self for targetless, and refuses players/non-self/compound",
         %{lib: lib} do
      # Targetless spell -> self kicker
      assert [{%{effect: {:if, {:paid_cost?, :kicker}, {:draw_cards, :controller, 1}, nil}}, _}] =
               Matcher.all_matches(lib, norm_ability("Draw a card if it was kicked."),
                 spell_card?: true
               )

      # Single kickable target -> target slot kicker
      assert [
               {%{
                  effect:
                    {:if, {:paid_cost?, :kicker, {:slot, :t1}}, {:destroy, {:slot, :t1}}, nil}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability("Destroy target creature if it was kicked."),
                 spell_card?: true
               )

      # Player target -> refused (players cannot be kicked)
      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("Target player draws a card if it was kicked."),
                 spell_card?: true
               )

      # Multiple targets -> refused (ambiguous "it" referent)
      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("Destroy up to two target creatures if it was kicked."),
                 spell_card?: true
               )

      # Non-self object reference without target -> refused (cannot bind "it" to {SELF})
      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("When {SELF} enters, untap enchanted creature if it was kicked."),
                 spell_card?: false
               )

      # Compound "and" / ", then" before trailing "if" -> refused
      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("Draw a card and gain 1 life if you attacked this turn."),
                 spell_card?: true
               )

      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("Scry 1, then draw a card if you attacked this turn."),
                 spell_card?: true
               )
    end

    test "source vs triggering object: LKI self-dies condition refuses non-self-dies triggers", %{
      lib: lib
    } do
      assert [{%{condition: {:not, {:lki_matches, :self, {:subtype, "Demon"}}}}, _}] =
               Matcher.all_matches(
                 lib,
                 norm_ability("When {SELF} dies, if it wasn't a Demon, draw a card."),
                 spell_card?: false
               )

      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("When {SELF} enters, if it wasn't a Demon, draw a card."),
                 spell_card?: false
               )

      assert [] ==
               Matcher.all_matches(
                 lib,
                 norm_ability("Whenever a creature dies, if it wasn't a Demon, draw a card."),
                 spell_card?: false
               )
    end

    test "Validator rejects trigger-only :triggering_player referent in static and activation positions" do
      trig_player_cond =
        {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}

      static_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        condition: trig_player_cond,
        modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
        source_zones: [:battlefield]
      }

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(static_ab)

      act_ab = %{
        id: {:line, 1},
        line: 1,
        kind: :activated,
        cost: [:tap],
        targets: [],
        effect: {:draw_cards, :controller, 1},
        activation_condition: trig_player_cond,
        source_zones: [:battlefield]
      }

      assert {:error, {:invalid_triggering_player_context, _}} =
               Validator.validate_ability(act_ab)
    end

    test "compound activation restriction combines timing and activation_condition via Matcher",
         %{
           lib: lib
         } do
      assert [
               {%{
                  kind: :activated,
                  timing: :sorcery,
                  activation_condition: {:attacked_this_turn, :controller}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability(
                   "{T}: Draw a card. Activate only as a sorcery and only if you attacked this turn."
                 ),
                 spell_card?: false
               )
    end

    test "clause-level unless_condition works in spell context as well as replacement context", %{
      lib: lib
    } do
      assert [
               {%{
                  effect:
                    {:if, {:not, {:attacked_this_turn, :controller}},
                     {:discard_cards, :controller, 1}, nil}
                }, _}
             ] =
               Matcher.all_matches(
                 lib,
                 norm_ability("Discard a card unless you attacked this turn."),
                 spell_card?: true
               )
    end
  end

  describe "YAML condition decoder parity" do
    test "Decoder.Expressions.decode_cond_ir/1 decodes condition IR shapes cleanly" do
      yaml_cases = [
        {["paid_cost?", "kicker"], {:paid_cost?, :kicker}},
        {["paid_cost?", "kicker", ["slot", "t1"]], {:paid_cost?, :kicker, {:slot, :t1}}},
        {"creature_died_this_turn", :creature_died_this_turn},
        {"permanent_left_under_your_control", :permanent_left_under_your_control},
        {["lost_life_this_turn", "each_opponent"], {:lost_life_this_turn, :each_opponent}},
        {["not", ["lki_matches", "self", ["subtype", "Demon"]]],
         {:not, {:lki_matches, :self, {:subtype, "Demon"}}}},
        {["matches", "self", "attacking"], {:matches, :self, :attacking}},
        {["matches", "enchanted_object", ["not", "tapped"]],
         {:matches, :enchanted_object, {:not, :tapped}}},
        {["targets_match", ["and", ["permanent", ["type", "creature"], "tapped"]]],
         {:targets_match, {:and, [:permanent, {:type, :creature}, :tapped]}}},
        {["cmp", "gte", ["count", ["objects_in", "your_graveyard", "card"]], 7],
         {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, 7}},
        {["cmp", "eq", ["count", ["objects_in", ["hand_of", "triggering_player"], "card"]], 0],
         {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}},
        {[
           "exists",
           [
             "objects_in",
             "battlefield",
             ["and", ["permanent", ["subtype", "Swamp"], ["controller", "you"]]]
           ]
         ],
         {:exists,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:subtype, "Swamp"}, {:controller, :you}]}}}}
      ]

      for {yaml, expected} <- yaml_cases do
        assert {:ok, ^expected} = Expressions.decode_cond_ir(yaml)
        assert :ok == Validator.validate_cond_expr(expected, nil, MapSet.new([:t1]))
      end
    end
  end

  defp norm_ability(text) do
    %Normalizer.NormalizedAbility{line: 1, text: text, raw: text, bullets: nil}
  end

  defp extract_referents(ir) do
    ir
    |> collect_referents(MapSet.new())
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp collect_referents(:self, acc), do: MapSet.put(acc, :self)
  defp collect_referents(:other, acc), do: MapSet.put(acc, :other)
  defp collect_referents(:triggering_player, acc), do: MapSet.put(acc, :triggering_player)
  defp collect_referents(:triggering_object, acc), do: MapSet.put(acc, :triggering_object)
  defp collect_referents(:enchanted_object, acc), do: MapSet.put(acc, :enchanted_object)
  defp collect_referents({:paid_cost?, :kicker}, acc), do: MapSet.put(acc, :kicker_self)

  defp collect_referents({:targets_match, pred}, acc),
    do: collect_referents(pred, MapSet.put(acc, :targets))

  defp collect_referents(tuple, acc) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.reduce(acc, &collect_referents/2)
  end

  defp collect_referents(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_referents/2)
  end

  defp collect_referents(_other, acc), do: acc
end
