defmodule Preme.Templates.ConditionGrammar do
  @moduledoc """
  Single shared grammar and position-contract registry for condition slots in
  the PREME template compiler.

  Follows the domain-contract pattern of `Preme.Templates.SubjectGrammar`:

    * Each condition position (`positions/0`) declares one explicit contract in
      `@position_contracts` naming its required syntactic prefix (`""`, `"if "`,
      or `"If "`), allowed semantic categories, allowed referents, explicit
      overlap exclusions protecting competing whole-line/prefix templates,
      error tag, sample IR, and sentence forms.
    * Each condition rule is declared once with its semantic category,
      referents, pattern grammar, IR constructor, and explicit per-position
      support options.
    * Both slot regex fragments (`regex_fragment/1`) and anchored parsers
      (`parse/2`) derive from the same rule pattern definitions, preventing
      regex/parser drift.
    * Parsing evaluates all enabled rules for a position without an
      order-dependent fallback chain; if more than one rule matches, `parse/2`
      fails loudly with `{:error, {:ambiguous_condition, pos, rule_ids, raw}}`,
      and any referent outside `contract.allowed_referents` is rejected.
  """

  alias Preme.Characteristics
  alias Preme.QualityPredicates
  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes

  use Preme.Templates.ClauseRecorder,
    prefixes: ["parse_", "build_", "rule_pattern"],
    functions: [
      :parse,
      :parse_with_rules,
      :regex_fragment,
      :contract_for_position,
      :sample_value,
      :extract_referents
    ]

  @positions [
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

  @multicolored_pred QualityPredicates.multicolored()

  @pos_number_words %{
    "one" => 1,
    "two" => 2,
    "three" => 3,
    "four" => 4,
    "five" => 5,
    "six" => 6,
    "seven" => 7,
    "eight" => 8,
    "nine" => 9,
    "ten" => 10,
    "eleven" => 11,
    "twelve" => 12,
    "thirteen" => 13,
    "fourteen" => 14,
    "fifteen" => 15,
    "sixteen" => 16,
    "seventeen" => 17,
    "eighteen" => 18,
    "nineteen" => 19,
    "twenty" => 20
  }

  @card_color_map %{
    "white" => :white,
    "blue" => :blue,
    "black" => :black,
    "red" => :red,
    "green" => :green
  }

  @plural_perm_noun_map %{
    "creatures" => {:and, [:permanent, {:type, :creature}]},
    "lands" => {:and, [:permanent, {:type, :land}]},
    "artifacts" => {:and, [:permanent, {:type, :artifact}]},
    "enchantments" => {:and, [:permanent, {:type, :enchantment}]},
    "permanents" => :permanent
  }

  @singular_perm_type_map %{
    "creature" => {:and, [:permanent, {:type, :creature}]},
    "land" => {:and, [:permanent, {:type, :land}]},
    "artifact" => {:and, [:permanent, {:type, :artifact}]},
    "enchantment" => {:and, [:permanent, {:type, :enchantment}]},
    "planeswalker" => {:and, [:permanent, {:type, :planeswalker}]},
    "permanent" => :permanent,
    "nonland permanent" => :nonland_permanent,
    "nontoken creature" => {:and, [:permanent, {:type, :creature}, :nontoken]}
  }

  @sentence_singular_perm_types [
    "artifact",
    "creature",
    "enchantment",
    "land",
    "planeswalker",
    "permanent"
  ]

  @pos_num_frag "[a-z]+|[1-9][0-9]*"
  @digits_frag "[1-9][0-9]*"
  @color_frag "white|blue|black|red|green"
  @plural_perm_frag "creatures|lands|artifacts|enchantments|permanents"
  @subtype_token_frag "Time Lord|[A-Z][A-Za-z'’-]*"
  @ac_desc_frag "(?:Time Lord|[A-Za-z'’-]+)(?: [A-Za-z'’-]+)?"
  @pt_counter_frag "(?:\\+(?:0|[1-9][0-9]*)\\/\\+(?:0|[1-9][0-9]*)|-(?:0|[1-9][0-9]*)\\/-(?:0|[1-9][0-9]*))"
  @counter_kind_frag @pt_counter_frag <> "|[a-z][a-z-]*"

  @position_contracts %{
    if_condition: %{
      prefix: "if ",
      allowed_categories: [
        :game_state,
        :turn_event,
        :hand_exile,
        :existential_player,
        :kicker,
        :targets
      ],
      allowed_referents: [:other, :kicker_self, :targets],
      error_tag: :invalid_if_condition,
      sample: {:attacked_this_turn, :controller},
      sentence_forms: [
        "When {SELF} enters, {cond:if_condition}, ...",
        "At the beginning of your {step:step_name}, {cond:if_condition}, ...",
        "At the beginning of combat on your turn, {cond:if_condition}, ...",
        "Whenever {SELF} attacks, {cond:if_condition}, ...",
        "At the beginning of each {step:step_name}, {cond:if_condition}, ...",
        "{SELF} enters with {count} {counter} counter(s) on it {cond:if_condition}.",
        "{SELF} costs {cost:mana_cost} less to cast {cond:if_condition}.",
        "You may pay {cost:mana_cost} rather than pay {SELF}'s mana cost {cond:if_condition}.",
        "<atomic clause> {cond:if_condition}."
      ],
      overlap_exclusions: %{
        control_singular_type: %{
          templates: ["trigger_self_enters_if_control_artifact"],
          reason:
            "Dedicated ETB prefix owns 'if you control an artifact'; widening if_condition to bare permanent types would double-match that prefix."
        }
      }
    },
    while_condition: %{
      prefix: "",
      allowed_categories: [:game_state],
      allowed_referents: [],
      error_tag: :invalid_while_condition,
      sample:
        {:exists,
         {:objects_in, :battlefield,
          {:and,
           [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}},
      sentence_forms: [
        "Whenever {SELF} attacks while {cond:while_condition}, ..."
      ],
      overlap_exclusions: %{}
    },
    self_dies_condition: %{
      prefix: "if ",
      allowed_categories: [:self_dies_lki],
      allowed_referents: [:self_lki],
      error_tag: :invalid_self_dies_condition,
      sample: {:not, {:lki_matches, :self, {:subtype, "Elf"}}},
      sentence_forms: [
        "When {SELF} dies, {cond:self_dies_condition}, ..."
      ],
      overlap_exclusions: %{}
    },
    static_condition: %{
      prefix: "",
      allowed_categories: [
        :game_state,
        :turn_event,
        :hand_exile,
        :existential_player,
        :self_state
      ],
      allowed_referents: [:self],
      error_tag: :invalid_static_condition,
      sample: :during_your_turn,
      sentence_forms: [
        "As long as {cond:static_condition}, {target:static_singular} gets {pt} and has {kws}.",
        "{target:static_singular} gets {pt} as long as {cond:static_condition}.",
        "{target:static_singular} gets an additional {pt} as long as {cond:static_condition}.",
        "{target:static_singular} gets {pt} and has {kws} as long as {cond:static_condition}.",
        "As long as {cond:static_condition}, {target:static_singular} has {kws}.",
        "{target:static_singular} can't be blocked as long as {cond:static_condition}.",
        "{target:static_singular} has {kws} as long as {cond:static_condition}.",
        "As long as {cond:static_condition}, {target:static_plural} get {pt}.",
        "{target:static_singular} can't attack or block unless {cond:static_condition}.",
        "{target:static_singular} gets {base}. It gets {alt} instead as long as {cond:static_condition}.",
        "As long as {cond:static_condition}, {target:static_singular} gets an additional {pt} and has {kws}.",
        "As long as {cond:static_condition}, {target:static_plural} have {kws}.",
        "As long as {cond:static_condition}, {target:static_singular} gets {pt} and has \"{inner}\""
      ],
      overlap_exclusions: %{
        existential_opponent_controls_color: %{
          templates: ["static_singular_pt_as_long_as_opponent_color_perm"],
          reason:
            "Dedicated static template owns 'as long as an opponent controls a {color} permanent'."
        },
        control_permanent_subtype: %{
          templates: ["static_singular_pt_as_long_as_control_basic_land_type"],
          reason:
            "Protects Sedge Sliver and basic-land-type static templates; static_condition restricts subtype checks to CreatureTypes."
        },
        control_singular_type: %{
          templates: ["static_as_long_as_control_artifact_pt_keywords"],
          reason: "Dedicated static template owns 'As long as you control an artifact, ...'."
        },
        control_count: %{
          templates: [
            "static_singular_pt_as_long_as_n_lands",
            "static_singular_pt_as_long_as_n_artifacts",
            "static_singular_keywords_as_long_as_n_artifacts"
          ],
          reason:
            "Dedicated static templates own 'as long as you control N or more lands/artifacts'."
        }
      }
    },
    self_condition: %{
      prefix: "",
      allowed_categories: [:self_state],
      allowed_referents: [:self],
      error_tag: :invalid_self_condition,
      sample: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3},
      sentence_forms: [
        "As long as {SELF} {cond:self_condition}, it has {kws} and is {tp} in addition to its other types."
      ],
      overlap_exclusions: %{}
    },
    self_as_long_as_condition: %{
      prefix: "",
      allowed_categories: [:self_state],
      allowed_referents: [:self],
      error_tag: :invalid_self_as_long_as_condition,
      sample: {:matches, :self, :attacking},
      sentence_forms: [
        "{SELF} has {kws:keyword_list} as long as {cond:self_as_long_as_condition}."
      ],
      overlap_exclusions: %{}
    },
    activation_condition: %{
      prefix: "",
      allowed_categories: [
        :game_state,
        :turn_event,
        :hand_exile,
        :existential_player,
        :self_state,
        :attached_state
      ],
      allowed_referents: [:self, :enchanted_object],
      error_tag: :invalid_activation_condition,
      sample: :during_your_turn,
      sentence_forms: [
        "<activated ability> Activate only if {cond:activation_condition}.",
        "<activated ability> Activate ... and only if {cond:activation_condition}."
      ],
      overlap_exclusions: %{}
    },
    unless_condition: %{
      prefix: "",
      allowed_categories: [:turn_event, :existential_player],
      allowed_referents: [],
      error_tag: :invalid_unless_condition,
      sample: {:attacked_this_turn, :controller},
      sentence_forms: [
        "{SELF} enters tapped unless {cond:unless_condition}.",
        "Discard {n:singular_one} card unless {cond:unless_condition}."
      ],
      overlap_exclusions: %{
        control_single_permanent: %{
          templates: [
            "self_enters_tapped_unless_subtype",
            "self_enters_tapped_unless_an_subtype",
            "self_enters_tapped_unless_planeswalker",
            "self_enters_tapped_unless_a_basic_land",
            "self_enters_tapped_unless_a_or_a_subtype",
            "self_enters_tapped_unless_a_or_an_subtype",
            "self_enters_tapped_unless_an_or_a_subtype"
          ],
          reason:
            "Dedicated enters-tapped-unless templates own subtype, basic land, and planeswalker control checks."
        },
        control_count: %{
          templates: [
            "self_enters_tapped_unless_more_other_lands",
            "self_enters_tapped_unless_fewer_other_lands",
            "self_enters_tapped_unless_basic_lands",
            "self_enters_tapped_unless_n_other_subtypes"
          ],
          reason: "Dedicated enters-tapped-unless templates own land and subtype count checks."
        }
      }
    },
    opponent_hand_condition: %{
      prefix: "if ",
      allowed_categories: [:triggering_player],
      allowed_referents: [:triggering_player],
      error_tag: :invalid_opponent_hand_condition,
      sample: {:cmp, :lte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 2},
      sentence_forms: [
        "At the beginning of each opponent's {step:step_name}, {cond:opponent_hand_condition}, ..."
      ],
      overlap_exclusions: %{}
    },
    sentence_if_condition: %{
      prefix: "If ",
      allowed_categories: [:game_state, :turn_event, :hand_exile],
      allowed_referents: [:other],
      error_tag: :invalid_sentence_if_condition,
      sample:
        {:exists,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:subtype, "Giant"}, {:controller, :you}]}}},
      sentence_forms: [
        "{cond:sentence_if_condition}, you may have {SELF} enter as a copy of {what}.",
        "{cond:sentence_if_condition}, draw {count} card.",
        "{cond:sentence_if_condition}, {who} gain {amount} life.",
        "{cond:sentence_if_condition}, scry {amount}.",
        "{cond:sentence_if_condition}, surveil {amount}."
      ],
      overlap_exclusions: %{
        kicked_self: %{
          templates: ["if_kicked:*", "self_enters_with_counters_if_kicked"],
          reason:
            "Matcher's sentence-level 'If {SELF} was kicked, ...' wrapper and replacement templates own kicked conditions."
        }
      }
    }
  }

  # --- Group A: Common game-state, turn-event, hand/exile, and existential-player rules ---

  @literal_rules [
    %{
      id: :attacked_this_turn,
      text: "you attacked this turn",
      category: :turn_event,
      referents: [],
      ir: {:attacked_this_turn, :controller},
      positions: [:if_condition, :activation_condition, :unless_condition, :sentence_if_condition]
    },
    %{
      id: :permanent_left_under_your_control,
      text: "a permanent left the battlefield under your control this turn",
      category: :turn_event,
      referents: [],
      ir: :permanent_left_under_your_control,
      positions: [:if_condition]
    },
    %{
      id: :creature_died_this_turn,
      text: "a creature died this turn",
      category: :turn_event,
      referents: [],
      ir: :creature_died_this_turn,
      positions: [:if_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :opponent_lost_life_this_turn,
      text: "an opponent lost life this turn",
      category: :turn_event,
      referents: [],
      ir: {:lost_life_this_turn, :each_opponent},
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :hand_empty,
      text: "you have no cards in hand",
      category: :hand_exile,
      referents: [],
      ir: {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0},
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :opponent_hand_empty,
      text: "an opponent has no cards in hand",
      category: :hand_exile,
      referents: [],
      ir: :any_opponent_has_no_cards_in_hand,
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :hand_nonempty,
      text: "you have a card in hand",
      category: :hand_exile,
      referents: [],
      ir: {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1},
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :exile_own,
      text: "you own a card in exile",
      category: :hand_exile,
      referents: [],
      ir: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}},
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :exile_opponent,
      text: "an opponent owns a card in exile",
      category: :hand_exile,
      referents: [],
      ir: {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}},
      positions: [:if_condition, :static_condition, :activation_condition, :sentence_if_condition]
    },
    %{
      id: :existential_player_no_cards,
      text: "a player has no cards in hand",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :any_player, {:zone_count_cmp, :hand, :eq, 0}},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_poisoned,
      text: "an opponent is poisoned",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 1}},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_discarded,
      text: "an opponent discarded a card this turn",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :opponent, :discarded_card_this_turn},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_damaged,
      text: "an opponent was dealt damage this turn",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :opponent, :dealt_damage_this_turn},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_more_life,
      text: "an opponent has more life than you",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :opponent, :more_life_than_controller},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_more_hand,
      text: "an opponent has more cards in hand than you",
      category: :existential_player,
      referents: [],
      ir: {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_more_lands,
      text: "an opponent controls more lands than you",
      category: :existential_player,
      referents: [],
      ir:
        {:any_player_satisfies, :opponent,
         {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_more_creatures,
      text: "an opponent controls more creatures than you",
      category: :existential_player,
      referents: [],
      ir:
        {:any_player_satisfies, :opponent,
         {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :existential_opponent_multicolored,
      text: "an opponent controls a multicolored permanent",
      category: :existential_player,
      referents: [],
      ir:
        {:any_player_satisfies, :opponent,
         {:controls_count_cmp, {:and, [:permanent, @multicolored_pred]}, :gte, 1}},
      positions: [:if_condition, :static_condition, :activation_condition]
    },
    %{
      id: :life_gt_starting,
      text: "your life total is greater than your starting life total",
      category: :game_state,
      referents: [],
      ir: {:cmp, :gt, {:life_total, :controller}, {:starting_life, :controller}},
      positions: [:static_condition]
    },
    # --- Group B: Context-dependent literal rules ---
    %{
      id: :kicked_self,
      text: "it was kicked",
      category: :kicker,
      referents: [:kicker_self],
      ir: {:paid_cost?, :kicker},
      positions: [:if_condition]
    },
    %{
      id: :targets_tapped_creature,
      text: "it targets a tapped creature",
      category: :targets,
      referents: [:targets],
      ir: {:targets_match, {:and, [:permanent, {:type, :creature}, :tapped]}},
      positions: [:if_condition]
    },
    %{
      id: :self_attacking,
      text: "it's attacking",
      category: :self_state,
      referents: [:self],
      ir: {:matches, :self, :attacking},
      positions: [:self_as_long_as_condition]
    },
    %{
      id: :triggering_player_hand_empty,
      text: "that player has no cards in hand",
      category: :triggering_player,
      referents: [:triggering_player],
      ir: {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0},
      positions: [:opponent_hand_condition]
    }
  ]

  @parameterized_rules [
    %{
      id: :gained_life_this_turn,
      category: :turn_event,
      referents: [],
      sample_phrase: "you've gained two or more life this turn",
      positions: %{
        if_condition: %{},
        sentence_if_condition: %{}
      }
    },
    %{
      id: :hand_count_cmp,
      category: :hand_exile,
      referents: [],
      sample_phrase: "you have two or more cards in hand",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{},
        sentence_if_condition: %{}
      }
    },
    %{
      id: :hand_count_eq,
      category: :hand_exile,
      referents: [],
      sample_phrase: "you have exactly two cards in your hand",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{},
        sentence_if_condition: %{}
      }
    },
    %{
      id: :graveyard_count,
      category: :game_state,
      referents: [],
      sample_phrase: "there are seven or more cards in your graveyard",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{},
        sentence_if_condition: %{}
      }
    },
    %{
      id: :graveyard_instant_sorcery_count,
      category: :game_state,
      referents: [],
      sample_phrase: "there are two or more instant and/or sorcery cards in your graveyard",
      positions: %{
        static_condition: %{}
      }
    },
    %{
      id: :battlefield_creature_count,
      category: :game_state,
      referents: [],
      sample_phrase: "there are 3 or more creatures on the battlefield",
      positions: %{
        if_condition: %{},
        sentence_if_condition: %{}
      }
    },
    %{
      id: :control_count,
      category: :game_state,
      referents: [],
      sample_phrase: "you control two or more lands",
      positions: %{
        if_condition: %{allow_color?: false},
        activation_condition: %{allow_color?: true},
        sentence_if_condition: %{allow_color?: false}
      }
    },
    %{
      id: :control_none,
      category: :game_state,
      referents: [],
      sample_phrase: "you control no creatures",
      positions: %{
        activation_condition: %{}
      }
    },
    %{
      id: :control_creature_power,
      category: :game_state,
      referents: [],
      sample_phrase: "you control a creature with power 4 or greater",
      positions: %{
        if_condition: %{allow_another?: true, number_mode: :digits},
        while_condition: %{allow_another?: false, number_mode: :digits},
        activation_condition: %{allow_another?: false, number_mode: :digits},
        sentence_if_condition: %{allow_another?: true, number_mode: :pos_number}
      }
    },
    %{
      id: :total_power,
      category: :game_state,
      referents: [],
      sample_phrase: "creatures you control have total power 8 or greater",
      positions: %{
        if_condition: %{number_mode: :digits},
        activation_condition: %{number_mode: :pos_number},
        sentence_if_condition: %{number_mode: :pos_number}
      }
    },
    %{
      id: :control_single_permanent,
      category: :game_state,
      referents: [],
      sample_phrase: "you control a Goblin",
      positions: %{
        if_condition: %{
          mode: :subtype_only,
          allow_another?: true,
          subtype_scope: :creature,
          include_permanent_tag?: false,
          unknown_subtype_error: :unknown_creature_type_in_condition,
          word_boundary?: false
        },
        static_condition: %{
          mode: :subtype_only,
          allow_another?: false,
          subtype_scope: :creature,
          include_permanent_tag?: true,
          unknown_subtype_error: :unknown_creature_type_in_condition,
          word_boundary?: true
        },
        sentence_if_condition: %{
          mode: :type_or_permanent_subtype,
          allow_another?: true,
          subtype_scope: :permanent,
          include_permanent_tag?: true,
          unknown_subtype_error: :unknown_permanent_subtype_in_condition,
          word_boundary?: false
        },
        activation_condition: %{
          mode: :descriptor_with_optional_or,
          allow_another?: false,
          subtype_scope: :permanent,
          include_permanent_tag?: true,
          unknown_subtype_error: :invalid_activation_condition,
          word_boundary?: false
        }
      }
    },
    %{
      id: :life_at_least,
      category: :game_state,
      referents: [],
      sample_phrase: "you have 30 or more life",
      positions: %{
        static_condition: %{}
      }
    },
    %{
      id: :life_above_starting,
      category: :game_state,
      referents: [],
      sample_phrase: "your life total is at least 10 greater than your starting life total",
      positions: %{
        static_condition: %{form: :greater_than_starting, number_mode: :digits},
        activation_condition: %{form: :more_than_starting, number_mode: :pos_number}
      }
    },
    %{
      id: :any_player_controls_color,
      category: :game_state,
      referents: [],
      sample_phrase: "any player controls a green permanent",
      positions: %{
        static_condition: %{}
      }
    },
    %{
      id: :existential_life_lte,
      category: :existential_player,
      referents: [],
      sample_phrase: "a player has 10 or less life",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{},
        unless_condition: %{}
      }
    },
    %{
      id: :existential_opponent_gy_count,
      category: :existential_player,
      referents: [],
      sample_phrase: "an opponent has 7 or more cards in their graveyard",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{}
      }
    },
    %{
      id: :existential_opponent_poison_count,
      category: :existential_player,
      referents: [],
      sample_phrase: "an opponent has 3 or more poison counters",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{}
      }
    },
    %{
      id: :existential_opponent_controls_count,
      category: :existential_player,
      referents: [],
      sample_phrase: "an opponent controls 3 or more artifacts",
      positions: %{
        if_condition: %{},
        static_condition: %{},
        activation_condition: %{}
      }
    },
    %{
      id: :existential_opponent_controls_color,
      category: :existential_player,
      referents: [],
      sample_phrase: "an opponent controls a red permanent",
      positions: %{
        if_condition: %{},
        activation_condition: %{}
      }
    },
    # --- Group B: Context-dependent parameterized rules ---
    %{
      id: :self_counters_plural,
      category: :self_state,
      referents: [:self],
      sample_phrase: "{SELF} has three or more +1/+1 counters on it",
      positions: %{
        static_condition: %{form: :self_has},
        activation_condition: %{form: :self_has},
        self_condition: %{form: :bare_has},
        self_as_long_as_condition: %{form: :it_has}
      }
    },
    %{
      id: :self_counters_there_are,
      category: :self_state,
      referents: [:self],
      sample_phrase: "there are two or more charge counters on {SELF}",
      positions: %{
        activation_condition: %{}
      }
    },
    %{
      id: :self_counter_singular,
      category: :self_state,
      referents: [:self],
      sample_phrase: "has a divinity counter on it",
      positions: %{
        self_condition: %{form: :bare_has},
        self_as_long_as_condition: %{form: :it_has}
      }
    },
    %{
      id: :self_stat_cmp,
      category: :self_state,
      referents: [:self],
      sample_phrase: "{SELF}'s power is 4 or greater",
      positions: %{
        activation_condition: %{}
      }
    },
    %{
      id: :enchanted_tapped_state,
      category: :attached_state,
      referents: [:enchanted_object],
      sample_phrase: "enchanted creature is untapped",
      positions: %{
        activation_condition: %{}
      }
    },
    %{
      id: :self_dies_not_subtype,
      category: :self_dies_lki,
      referents: [:self_lki],
      sample_phrase: "it wasn't a Demon",
      positions: %{
        self_dies_condition: %{}
      }
    },
    %{
      id: :triggering_player_hand_cmp,
      category: :triggering_player,
      referents: [:triggering_player],
      sample_phrase: "that player has 2 or fewer cards in hand",
      positions: %{
        opponent_hand_condition: %{}
      }
    }
  ]

  # --- Public introspection ---

  @doc "Returns the ordered list of all ten condition slot positions."
  @spec positions() :: [atom()]
  def positions, do: @positions

  @doc "Returns `true` iff `pos` is a registered condition position."
  @spec position?(term()) :: boolean()
  def position?(pos), do: Map.has_key?(@position_contracts, pos)

  @doc "Returns the contract map for condition position `pos`."
  @spec contract_for_position(atom()) ::
          {:ok, map()} | {:error, {:unknown_condition_position, term()}}
  def contract_for_position(pos) do
    case Map.fetch(@position_contracts, pos) do
      {:ok, contract} -> {:ok, contract}
      :error -> {:error, {:unknown_condition_position, pos}}
    end
  end

  @doc "Returns the contract map for `pos`, raising `ArgumentError` if unknown."
  @spec contract_for_position!(atom()) :: map()
  def contract_for_position!(pos) do
    case contract_for_position(pos) do
      {:ok, contract} -> contract
      {:error, _} -> raise ArgumentError, "unknown condition position: #{inspect(pos)}"
    end
  end

  @doc "Returns all canonical condition rules (literal and parameterized)."
  @spec rules() :: [map()]
  def rules do
    Enum.map(@literal_rules, &Map.put(&1, :kind, :literal)) ++
      Enum.map(@parameterized_rules, &Map.put(&1, :kind, :parameterized))
  end

  @doc "Returns `{rule, pos_opts}` pairs enabled for condition position `pos`."
  @spec rules_for_position(atom()) :: [{map(), map()}]
  def rules_for_position(pos) do
    _ = contract_for_position!(pos)

    lit =
      for r <- @literal_rules, pos in r.positions do
        {Map.put(r, :kind, :literal), %{}}
      end

    param =
      for r <- @parameterized_rules, Map.has_key?(r.positions, pos) do
        {Map.put(r, :kind, :parameterized), Map.fetch!(r.positions, pos)}
      end

    lit ++ param
  end

  @doc "Returns the static sample IR value for `pos` (used by `Slots.sample_value/2`)."
  @spec sample_value(atom()) :: term()
  def sample_value(pos), do: contract_for_position!(pos).sample

  @doc "Returns the plural permanent noun predicate map (shared with `Slots.manifest_tables/0`)."
  @spec plural_perm_nouns() :: %{optional(String.t()) => term()}
  def plural_perm_nouns, do: @plural_perm_noun_map

  @doc "Returns the literal lookup table for `:unless_condition` (for `Slots.manifest_tables/0`)."
  @spec unless_condition_literals() :: %{optional(String.t()) => term()}
  def unless_condition_literals do
    for r <- @literal_rules, :unless_condition in r.positions, into: %{} do
      {r.text, r.ir}
    end
  end

  @doc "Returns closed tables and contracts for `Preme.Templates.Manifest`."
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      positions: @positions,
      position_contracts: @position_contracts,
      literal_rules: Map.new(@literal_rules, fn r -> {r.id, r.text} end),
      parameterized_rule_ids: Enum.map(@parameterized_rules, & &1.id),
      rules_by_position:
        Map.new(@positions, fn pos ->
          {pos, rules_for_position(pos) |> Enum.map(fn {r, _opts} -> r.id end)}
        end),
      singular_perm_types: @singular_perm_type_map,
      plural_perm_nouns: @plural_perm_noun_map,
      card_colors: @card_color_map,
      unless_condition_literals: unless_condition_literals()
    }
  end

  # --- Regex fragment generation (derived directly from rule patterns) ---

  @doc """
  Builds the regex fragment matching every rule currently registered in
  `ConditionGrammar` for `pos` (including `contract.prefix`).
  """
  @spec regex_fragment(atom()) :: String.t()
  def regex_fragment(pos) do
    contract = contract_for_position!(pos)
    body_frags = body_regex_fragments(pos)

    body =
      case body_frags do
        [] -> "(?!x)x"
        [single] -> single
        many -> "(?:" <> Enum.join(many, "|") <> ")"
      end

    Regex.escape(contract.prefix) <> body
  end

  defp body_regex_fragments(pos) do
    lit_frags =
      @literal_rules
      |> Enum.filter(&(pos in &1.positions))
      |> Enum.map(& &1.text)
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map(&Regex.escape/1)

    param_frags =
      for r <- @parameterized_rules, Map.has_key?(r.positions, pos) do
        rule_pattern(r.id, Map.fetch!(r.positions, pos), false)
      end

    lit_frags ++ param_frags
  end

  # --- Parsing (zero order-dependent fallback, explicit ambiguity & referent enforcement) ---

  @doc """
  Parses `raw` according to `pos`'s contract and enabled rules.

  Returns `{:ok, cond_ir}` on a unique, referent-legal match;
  `{:error, {:ambiguous_condition, pos, rule_ids, raw}}` if multiple rules
  match; `{:error, {:forbidden_condition_referent, pos, bad_refs, raw}}` if a
  rule produces a referent disallowed by `pos`'s contract; or the position's
  error tuple.
  """
  @spec parse(atom(), String.t()) :: {:ok, term()} | {:error, term()}
  def parse(pos, raw) when is_binary(raw) do
    contract = contract_for_position!(pos)
    parse_with_rules(pos, raw, rules_for_position(pos), contract)
  end

  @doc """
  Parses `raw` for `pos` against an explicit `rule_entries` list (`[{rule, pos_opts}]`)
  and `contract`. Used directly by `parse/2` and by ambiguity/referent contract tests.
  """
  @spec parse_with_rules(atom(), String.t(), [{map(), map()}], map()) ::
          {:ok, term()} | {:error, term()}
  def parse_with_rules(pos, raw, rule_entries, contract) when is_binary(raw) do
    trimmed = String.trim(raw)

    case strip_required_prefix(trimmed, contract.prefix) do
      {:ok, body} ->
        evaluate_rules(pos, body, raw, rule_entries, contract)

      :nomatch ->
        {:error, {contract.error_tag, raw}}
    end
  end

  defp strip_required_prefix(trimmed, ""), do: {:ok, trimmed}

  defp strip_required_prefix(trimmed, prefix) do
    if String.starts_with?(trimmed, prefix) do
      {:ok, String.replace_prefix(trimmed, prefix, "")}
    else
      :nomatch
    end
  end

  defp evaluate_rules(pos, body, raw, rule_entries, contract) do
    {oks, errs} =
      Enum.reduce(rule_entries, {[], []}, fn {rule, pos_opts}, {ok_acc, err_acc} ->
        case match_rule(rule, body, pos_opts, raw) do
          :nomatch -> {ok_acc, err_acc}
          {:ok, ir} -> {[{rule.id, ir} | ok_acc], err_acc}
          {:error, reason} -> {ok_acc, [{rule.id, reason} | err_acc]}
        end
      end)

    case Enum.reverse(oks) do
      [{_rule_id, ir}] ->
        check_allowed_referents(pos, ir, contract.allowed_referents, raw)

      [] ->
        case Enum.reverse(errs) do
          [{_rule_id, reason} | _] -> {:error, reason}
          [] -> {:error, {contract.error_tag, raw}}
        end

      many ->
        {:error, {:ambiguous_condition, pos, Enum.map(many, &elem(&1, 0)), raw}}
    end
  end

  defp check_allowed_referents(pos, ir, allowed_referents, raw) do
    found = extract_referents(ir)
    disallowed = found -- allowed_referents

    if disallowed == [] do
      {:ok, ir}
    else
      {:error, {:forbidden_condition_referent, pos, disallowed, raw}}
    end
  end

  @doc "Extracts the sorted list of context-sensitive referents present in condition IR `ir`."
  @spec extract_referents(term()) :: [atom()]
  def extract_referents(ir) do
    ir
    |> collect_referents(MapSet.new())
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp collect_referents({:lki_matches, :self, pred}, acc),
    do: collect_referents(pred, MapSet.put(acc, :self_lki))

  defp collect_referents({:paid_cost?, :kicker}, acc),
    do: MapSet.put(acc, :kicker_self)

  defp collect_referents({:targets_match, pred}, acc),
    do: collect_referents(pred, MapSet.put(acc, :targets))

  defp collect_referents(:self, acc), do: MapSet.put(acc, :self)
  defp collect_referents(:other, acc), do: MapSet.put(acc, :other)
  defp collect_referents(:enchanted_object, acc), do: MapSet.put(acc, :enchanted_object)
  defp collect_referents(:triggering_player, acc), do: MapSet.put(acc, :triggering_player)
  defp collect_referents(:triggering_object, acc), do: MapSet.put(acc, :triggering_object)

  defp collect_referents(tuple, acc) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.reduce(acc, &collect_referents/2)
  end

  defp collect_referents(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_referents/2)
  end

  defp collect_referents(_other, acc), do: acc

  # --- Shared pattern definitions (single source for both regex_fragment/1 and parse/2) ---

  defp cap(frag, true), do: "(" <> frag <> ")"
  defp cap(frag, false), do: "(?:" <> frag <> ")"

  defp number_frag(:digits), do: @digits_frag
  defp number_frag(:pos_number), do: @pos_num_frag

  defp rule_pattern(:gained_life_this_turn, _opts, c),
    do: "you've gained " <> cap(@pos_num_frag, c) <> " or more life this turn"

  defp rule_pattern(:hand_count_cmp, _opts, c),
    do:
      "you have " <>
        cap(@pos_num_frag, c) <> " or " <> cap("more|fewer", c) <> " cards in hand"

  defp rule_pattern(:hand_count_eq, _opts, c),
    do: "you have exactly " <> cap(@pos_num_frag, c) <> " cards in (?:your )?hand"

  defp rule_pattern(:graveyard_count, _opts, c),
    do: "there are " <> cap(@pos_num_frag, c) <> " or more cards in your graveyard"

  defp rule_pattern(:graveyard_instant_sorcery_count, _opts, c),
    do:
      "there are " <>
        cap(@pos_num_frag, c) <> " or more instant and/or sorcery cards in your graveyard"

  defp rule_pattern(:battlefield_creature_count, _opts, c),
    do: "there are " <> cap(@pos_num_frag, c) <> " or more creatures on the battlefield"

  defp rule_pattern(:control_count, %{allow_color?: allow_color?}, c) do
    color_part = if allow_color?, do: "(?:" <> cap(@color_frag, c) <> " )?", else: ""

    "you control " <>
      cap(@pos_num_frag, c) <> " or more " <> color_part <> cap(@plural_perm_frag, c)
  end

  defp rule_pattern(:control_none, _opts, c),
    do: "you control no " <> cap(@plural_perm_frag, c)

  defp rule_pattern(
         :control_creature_power,
         %{allow_another?: allow_another?, number_mode: mode},
         c
       ) do
    det_part = if allow_another?, do: cap("another|a", c), else: "a"

    "you control " <>
      det_part <> " creature with power " <> cap(number_frag(mode), c) <> " or greater"
  end

  defp rule_pattern(:total_power, %{number_mode: mode}, c),
    do: "creatures you control have total power " <> cap(number_frag(mode), c) <> " or greater"

  defp rule_pattern(
         :control_single_permanent,
         %{mode: :subtype_only, allow_another?: allow_another?, word_boundary?: wb?},
         c
       ) do
    det = if allow_another?, do: "another|an|a", else: "an|a"
    suffix = if wb? and not c, do: "\\b", else: ""
    "you control " <> cap(det, c) <> " " <> cap(@subtype_token_frag, c) <> suffix
  end

  defp rule_pattern(:control_single_permanent, %{mode: :type_or_permanent_subtype}, c) do
    noun_frag = Enum.join(@sentence_singular_perm_types, "|") <> "|" <> @subtype_token_frag
    "you control " <> cap("another|an|a", c) <> " " <> cap(noun_frag, c)
  end

  defp rule_pattern(:control_single_permanent, %{mode: :descriptor_with_optional_or}, c) do
    "you control an? " <> cap(@ac_desc_frag, c) <> "(?: or an? " <> cap(@ac_desc_frag, c) <> ")?"
  end

  defp rule_pattern(:life_at_least, _opts, c),
    do: "you have " <> cap(@digits_frag, c) <> " or more life"

  defp rule_pattern(:life_above_starting, %{form: :greater_than_starting, number_mode: mode}, c),
    do:
      "your life total is at least " <>
        cap(number_frag(mode), c) <> " greater than your starting life total"

  defp rule_pattern(:life_above_starting, %{form: :more_than_starting, number_mode: mode}, c),
    do:
      "you have at least " <>
        cap(number_frag(mode), c) <> " life more than your starting life total"

  defp rule_pattern(:any_player_controls_color, _opts, c),
    do: "any player controls a " <> cap(@color_frag, c) <> " permanent"

  defp rule_pattern(:existential_life_lte, _opts, c),
    do: cap("a player|an opponent", c) <> " has " <> cap(@pos_num_frag, c) <> " or less life"

  defp rule_pattern(:existential_opponent_gy_count, _opts, c),
    do: "an opponent has " <> cap(@pos_num_frag, c) <> " or more cards in their graveyard"

  defp rule_pattern(:existential_opponent_poison_count, _opts, c),
    do: "an opponent has " <> cap(@pos_num_frag, c) <> " or more poison counters"

  defp rule_pattern(:existential_opponent_controls_count, _opts, c),
    do:
      "an opponent controls " <> cap(@pos_num_frag, c) <> " or more " <> cap(@plural_perm_frag, c)

  defp rule_pattern(:existential_opponent_controls_color, _opts, c),
    do: "an opponent controls a " <> cap(@color_frag, c) <> " permanent"

  defp rule_pattern(:self_counters_plural, %{form: form}, c) do
    lead =
      case form do
        :self_has -> "\\{SELF\\} has "
        :bare_has -> "has "
        :it_has -> "it has "
      end

    lead <>
      cap(@pos_num_frag, c) <> " or more " <> cap(@counter_kind_frag, c) <> " counters on it"
  end

  defp rule_pattern(:self_counters_there_are, _opts, c) do
    "there are " <>
      cap(@pos_num_frag, c) <>
      " or more " <> cap(@counter_kind_frag, c) <> " counters on \\{SELF\\}"
  end

  defp rule_pattern(:self_counter_singular, %{form: form}, c) do
    lead =
      case form do
        :bare_has -> "has "
        :it_has -> "it has "
      end

    lead <> "(?:a|an|one|1) " <> cap(@counter_kind_frag, c) <> " counter on it"
  end

  defp rule_pattern(:self_stat_cmp, _opts, c) do
    "\\{SELF\\}'s " <>
      cap("power|toughness", c) <>
      " is " <> cap(@pos_num_frag, c) <> " or " <> cap("greater|less", c)
  end

  defp rule_pattern(:enchanted_tapped_state, _opts, c) do
    "enchanted " <>
      cap("creature|permanent|land|artifact", c) <> " is " <> cap("untapped|tapped", c)
  end

  defp rule_pattern(:self_dies_not_subtype, _opts, c) do
    "it wasn't an? " <> cap(@subtype_token_frag, c)
  end

  defp rule_pattern(:triggering_player_hand_cmp, _opts, c) do
    "that player has " <>
      cap(@pos_num_frag, c) <> " or " <> cap("fewer|more", c) <> " cards in hand"
  end

  # --- Rule matching & IR construction ---

  defp match_rule(%{kind: :literal, text: text, ir: ir}, body, _pos_opts, _raw) do
    if body == text, do: {:ok, ir}, else: :nomatch
  end

  defp match_rule(%{kind: :parameterized, id: id}, body, pos_opts, raw) do
    rx = compiled_rule_regex("\\A" <> rule_pattern(id, pos_opts, true) <> "\\z")

    case Regex.run(rx, body) do
      nil -> :nomatch
      [_full | captures] -> build_rule_ir(id, captures, pos_opts, raw)
    end
  end

  defp compiled_rule_regex(source) do
    key = {__MODULE__, :rx, source}

    case :persistent_term.get(key, nil) do
      nil ->
        rx = Regex.compile!(source, "u")
        :persistent_term.put(key, rx)
        rx

      rx ->
        rx
    end
  end

  defp build_rule_ir(:gained_life_this_turn, [n_raw], _opts, _raw) do
    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, :gte, {:life_gained_this_turn, :controller}, n}}
    end
  end

  defp build_rule_ir(:hand_count_cmp, [n_raw, dir], _opts, _raw) do
    cmp = if dir == "more", do: :gte, else: :lte

    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, cmp, {:count, {:objects_in, :your_hand, :card}}, n}}
    end
  end

  defp build_rule_ir(:hand_count_eq, [n_raw], _opts, _raw) do
    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, n}}
    end
  end

  defp build_rule_ir(:graveyard_count, [n_raw], _opts, _raw) do
    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}}
    end
  end

  defp build_rule_ir(:graveyard_instant_sorcery_count, [n_raw], _opts, _raw) do
    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok,
       {:cmp, :gte,
        {:count,
         {:objects_in, :your_graveyard,
          {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}, n}}
    end
  end

  defp build_rule_ir(:battlefield_creature_count, [n_raw], _opts, _raw) do
    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok,
       {:cmp, :gte,
        {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}}, n}}
    end
  end

  defp build_rule_ir(:control_count, [n_raw, noun], %{allow_color?: false}, _raw) do
    build_control_count(n_raw, "", noun)
  end

  defp build_rule_ir(:control_count, [n_raw, color_str, noun], %{allow_color?: true}, _raw) do
    build_control_count(n_raw, color_str, noun)
  end

  defp build_rule_ir(:control_none, [noun], _opts, _raw) do
    pred = append_controller_you(Map.fetch!(@plural_perm_noun_map, noun))
    {:ok, {:not, {:exists, {:objects_in, :battlefield, pred}}}}
  end

  defp build_rule_ir(
         :control_creature_power,
         [det, n_raw],
         %{allow_another?: true, number_mode: mode},
         _raw
       ) do
    with {:ok, n} <- parse_number_by_mode(n_raw, mode) do
      build_control_creature_power(det, n)
    end
  end

  defp build_rule_ir(
         :control_creature_power,
         [n_raw],
         %{allow_another?: false, number_mode: mode},
         _raw
       ) do
    with {:ok, n} <- parse_number_by_mode(n_raw, mode) do
      build_control_creature_power("a", n)
    end
  end

  defp build_rule_ir(:total_power, [n_raw], %{number_mode: mode}, _raw) do
    with {:ok, n} <- parse_number_by_mode(n_raw, mode) do
      {:ok,
       {:cmp, :gte,
        {:sum_stat, :power,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, n}}
    end
  end

  defp build_rule_ir(
         :control_single_permanent,
         [det, subtype],
         %{mode: :subtype_only} = opts,
         _raw
       ) do
    if valid_subtype_for_scope?(subtype, opts.subtype_scope) do
      perm_prefix = if opts.include_permanent_tag?, do: [:permanent], else: []
      preds = det_other_prefix(det) ++ perm_prefix ++ [{:subtype, subtype}, {:controller, :you}]
      {:ok, {:exists, {:objects_in, :battlefield, {:and, preds}}}}
    else
      {:error, {opts.unknown_subtype_error, subtype}}
    end
  end

  defp build_rule_ir(
         :control_single_permanent,
         [det, noun],
         %{mode: :type_or_permanent_subtype} = opts,
         _raw
       ) do
    if noun in @sentence_singular_perm_types do
      type_preds =
        if noun == "permanent",
          do: [:permanent],
          else: [:permanent, {:type, String.to_existing_atom(noun)}]

      preds = det_other_prefix(det) ++ type_preds ++ [{:controller, :you}]
      {:ok, {:exists, {:objects_in, :battlefield, {:and, preds}}}}
    else
      if valid_subtype_for_scope?(noun, opts.subtype_scope) do
        preds = det_other_prefix(det) ++ [:permanent, {:subtype, noun}, {:controller, :you}]
        {:ok, {:exists, {:objects_in, :battlefield, {:and, preds}}}}
      else
        {:error, {opts.unknown_subtype_error, noun}}
      end
    end
  end

  defp build_rule_ir(:control_single_permanent, [p1], %{mode: :descriptor_with_optional_or}, raw) do
    with {:ok, pred} <- parse_control_perm_descriptor(p1, raw) do
      {:ok, {:exists, {:objects_in, :battlefield, append_controller_you(pred)}}}
    end
  end

  defp build_rule_ir(
         :control_single_permanent,
         [p1, p2],
         %{mode: :descriptor_with_optional_or},
         raw
       ) do
    with {:ok, pred1} <- parse_control_perm_descriptor(p1, raw),
         {:ok, pred2} <- parse_control_perm_descriptor(p2, raw) do
      {:ok,
       {:or,
        [
          {:exists, {:objects_in, :battlefield, append_controller_you(pred1)}},
          {:exists, {:objects_in, :battlefield, append_controller_you(pred2)}}
        ]}}
    end
  end

  defp build_rule_ir(:life_at_least, [n_raw], _opts, _raw) do
    {:ok, {:cmp, :gte, {:life_total, :controller}, String.to_integer(n_raw)}}
  end

  defp build_rule_ir(:life_above_starting, [n_raw], %{number_mode: mode}, _raw) do
    with {:ok, n} <- parse_number_by_mode(n_raw, mode) do
      {:ok, {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, n}}}
    end
  end

  defp build_rule_ir(:any_player_controls_color, [color_str], _opts, _raw) do
    color = Map.fetch!(@card_color_map, color_str)
    {:ok, {:exists, {:objects_in, :battlefield, {:and, [:permanent, {:color, color}]}}}}
  end

  defp build_rule_ir(:existential_life_lte, [scope_str, n_raw], _opts, _raw) do
    scope = if scope_str == "a player", do: :any_player, else: :opponent

    case parse_pos_number(n_raw) do
      {:ok, n} -> {:ok, {:any_player_satisfies, scope, {:life_cmp, :lte, n}}}
      _ -> :nomatch
    end
  end

  defp build_rule_ir(:existential_opponent_gy_count, [n_raw], _opts, _raw) do
    case parse_pos_number(n_raw) do
      {:ok, n} ->
        {:ok, {:any_player_satisfies, :opponent, {:zone_count_cmp, :graveyard, :gte, n}}}

      _ ->
        :nomatch
    end
  end

  defp build_rule_ir(:existential_opponent_poison_count, [n_raw], _opts, _raw) do
    case parse_pos_number(n_raw) do
      {:ok, n} ->
        {:ok, {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, n}}}

      _ ->
        :nomatch
    end
  end

  defp build_rule_ir(:existential_opponent_controls_count, [n_raw, noun], _opts, _raw) do
    case parse_pos_number(n_raw) do
      {:ok, n} ->
        pred = Map.fetch!(@plural_perm_noun_map, noun)
        {:ok, {:any_player_satisfies, :opponent, {:controls_count_cmp, pred, :gte, n}}}

      _ ->
        :nomatch
    end
  end

  defp build_rule_ir(:existential_opponent_controls_color, [color_str], _opts, _raw) do
    color = Map.fetch!(@card_color_map, color_str)

    {:ok,
     {:any_player_satisfies, :opponent,
      {:controls_count_cmp, {:and, [:permanent, {:color, color}]}, :gte, 1}}}
  end

  defp build_rule_ir(:self_counters_plural, [n_raw, kind_raw], _opts, _raw) do
    build_self_counters_gte(n_raw, kind_raw)
  end

  defp build_rule_ir(:self_counters_there_are, [n_raw, kind_raw], _opts, _raw) do
    build_self_counters_gte(n_raw, kind_raw)
  end

  defp build_rule_ir(:self_counter_singular, [kind_raw], _opts, _raw) do
    with {:ok, kind} <- parse_counter_kind(kind_raw) do
      {:ok, {:cmp, :gte, {:object_stat, {:counters, kind}, :self}, 1}}
    end
  end

  defp build_rule_ir(:self_stat_cmp, [stat_str, n_raw, dir], _opts, _raw) do
    stat = if stat_str == "power", do: :power, else: :toughness
    cmp = if dir == "greater", do: :gte, else: :lte

    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, cmp, {:object_stat, stat, :self}, n}}
    end
  end

  defp build_rule_ir(:enchanted_tapped_state, [_noun, state_str], _opts, _raw) do
    pred = if state_str == "tapped", do: :tapped, else: {:not, :tapped}
    {:ok, {:matches, :enchanted_object, pred}}
  end

  defp build_rule_ir(:self_dies_not_subtype, [subtype], _opts, _raw) do
    if CreatureTypes.member?(subtype) do
      {:ok, {:not, {:lki_matches, :self, {:subtype, subtype}}}}
    else
      {:error, {:unknown_creature_type_in_condition, subtype}}
    end
  end

  defp build_rule_ir(:triggering_player_hand_cmp, [n_raw, dir], _opts, _raw) do
    cmp = if dir == "fewer", do: :lte, else: :gte

    with {:ok, n} <- parse_pos_number(n_raw) do
      {:ok, {:cmp, cmp, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, n}}
    end
  end

  # --- Shared IR builder helpers ---

  defp build_self_counters_gte(n_raw, kind_raw) do
    with {:ok, n} <- parse_pos_number(n_raw),
         {:ok, kind} <- parse_counter_kind(kind_raw) do
      {:ok, {:cmp, :gte, {:object_stat, {:counters, kind}, :self}, n}}
    end
  end

  defp parse_counter_kind(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Characteristics.valid_counter_kind_slot?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_counter_kind, raw}}
    end
  end

  defp build_control_count(n_raw, color_str, noun) do
    with {:ok, n} <- parse_pos_number(n_raw),
         {:ok, with_color} <-
           apply_optional_color_pred(Map.fetch!(@plural_perm_noun_map, noun), color_str) do
      pred = append_controller_you(with_color)
      {:ok, {:cmp, :gte, {:count, {:objects_in, :battlefield, pred}}, n}}
    end
  end

  defp build_control_creature_power(det, n) do
    parts =
      det_other_prefix(det) ++
        [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]

    {:ok, {:exists, {:objects_in, :battlefield, {:and, parts}}}}
  end

  defp parse_control_perm_descriptor(desc, raw) do
    case Map.fetch(@singular_perm_type_map, desc) do
      {:ok, pred} -> {:ok, pred}
      :error -> parse_subtype_perm_descriptor(desc, raw)
    end
  end

  defp parse_subtype_perm_descriptor(desc, raw) do
    cond do
      Subtypes.permanent_subtype?(desc) ->
        {:ok, {:and, [:permanent, {:subtype, desc}]}}

      match =
          Regex.run(
            ~r/\A(Time Lord|[A-Z][A-Za-z'’-]*) (creature|land|artifact|enchantment|planeswalker)\z/u,
            desc
          ) ->
        [_, sub, type_str] = match
        type_atom = String.to_existing_atom(type_str)

        if Subtypes.permanent_subtype?(sub) and
             Subtypes.correlated?(Subtypes.set_of(sub), [type_atom]) do
          {:ok, {:and, [:permanent, {:type, type_atom}, {:subtype, sub}]}}
        else
          {:error, {:invalid_activation_condition, raw}}
        end

      true ->
        {:error, {:invalid_activation_condition, raw}}
    end
  end

  defp valid_subtype_for_scope?(sub, :creature), do: CreatureTypes.member?(sub)
  defp valid_subtype_for_scope?(sub, :permanent), do: Subtypes.permanent_subtype?(sub)

  defp apply_optional_color_pred(base_pred, ""), do: {:ok, base_pred}

  defp apply_optional_color_pred(base_pred, color_str) do
    case Map.fetch(@card_color_map, color_str) do
      {:ok, c} -> {:ok, append_pred_conjunct(base_pred, {:color, c})}
      :error -> {:error, {:invalid_color, color_str}}
    end
  end

  defp append_controller_you({:and, parts}) when is_list(parts),
    do: {:and, parts ++ [{:controller, :you}]}

  defp append_controller_you(pred), do: {:and, [pred, {:controller, :you}]}

  defp append_pred_conjunct({:and, list}, extra), do: {:and, list ++ [extra]}
  defp append_pred_conjunct(single, extra), do: {:and, [single, extra]}

  defp det_other_prefix("another"), do: [:other]
  defp det_other_prefix(_det), do: []

  defp parse_number_by_mode(n_raw, :digits), do: {:ok, String.to_integer(n_raw)}

  defp parse_number_by_mode(n_raw, :pos_number) do
    case parse_pos_number(n_raw) do
      {:ok, n} -> {:ok, n}
      _ -> :nomatch
    end
  end

  defp parse_pos_number(raw) when is_binary(raw) do
    trimmed = String.trim(raw)
    lower = String.downcase(trimmed)

    cond do
      Map.has_key?(@pos_number_words, lower) ->
        {:ok, Map.fetch!(@pos_number_words, lower)}

      Regex.match?(~r/^[1-9][0-9]*$/, trimmed) ->
        {:ok, String.to_integer(trimmed)}

      true ->
        {:error, {:invalid_pos_number, raw}}
    end
  end
end
