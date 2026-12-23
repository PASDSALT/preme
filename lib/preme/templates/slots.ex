defmodule Preme.Templates.Slots do
  @moduledoc """
  Closed typed-slot registry, pattern compiler, value parser, and sample
  generator for the PREME template library.

  Template rules patterns in `priv/templates/` mix literal rules text with typed
  slot placeholders. This module validates placeholder declarations, compiles
  patterns into anchored or prefix-matching regular expressions, decodes captured
  substrings into canonical IR terms (with optional provenance tracing), and
  synthesizes type-valid samples for static template validation.

  ## Placeholder and literal syntax

    * `{name:type}` — declares a typed capture slot where `name` matches
      `[a-z][a-z0-9_]*` and `type` is a member of `slot_types/0`. Duplicate slot
      names and unknown types are rejected by `extract_slots/1`.
    * `{=name}` — matches a case-insensitive backreference to an earlier declared
      slot in the same pattern (`(?i:\\k<slot_name>)`).
    * Untyped brace tokens — `{SELF}`, `{GRANTOR}`, `{T}`, `{W}`–`{C}`, `{S}`,
      `{X}`, `{E}`, numeric generic mana symbols, and hybrid mana symbols are
      treated as literal rules tokens rather than slots; any other brace sequence
      is rejected as malformed.

  ## Compilation and decoding pipeline

    1. **Validation & reference extraction** (`extract_slots/1`, `extract_refs/1`) —
       ensures declared pattern slots and `"$slot_name"` references in YAML IR,
       envelopes, and target specs stay in sync.
    2. **Pattern compilation** (`compile_pattern/4`) — compiles each `{name:type}`
       to a named capture group `(?<slot_name>...)` using `slot_regex_fragment/2`
       (joining flat subject patterns with `Preme.Templates.SubjectGrammar`
       fragments for subject-domain slots) and extracts literal filter words for
       `Preme.Templates.WordFilter`.
    3. **Value decoding** (`parse_value/3`, `parse_value_with_trace/3`) — parses
       captured substrings into IR expressions or intermediate descriptors
       consumed by `Preme.Templates.Matcher`, enforcing closed vocabularies,
       mana-cost canonicality, subtype correlation (CR 205.3d), duplicate-cost
       limits (`Preme.CostLimits`), and recursive ability validity rules (emblems
       under CR 114.4–114.5, granted abilities under CR 613.1f, copy exceptions
       under CR 707.9, delayed bodies under CR 603.7, and reflexive bodies under
       CR 603.12).
    4. **Static checking samples** (`sample_value/2`) — produces valid IR values
       for every slot type so `Preme.Templates.Checker` can validate each
       template against `Preme.IR.Validator`.

  ## Supported slot families

    * **Numbers, stats, and dynamic values:** `:pos_number`, `:number`,
      `:singular_one`, `:plural_number`, `:mode_count`, `:ordinal`, `:pt_mod`,
      `:pt_set`, `:dynamic_pt_mod`, `:signed_x_pt_mod`, `:energy_amount`,
      `:dynamic_value`, and `:for_each_value`.
    * **Mana, costs, and payment actions:** `:mana_symbol`, `:mana_symbols`,
      `:mana_cost`, `:cycling_mana_cost`, `:x_mana_cost`, `:mana_restriction`,
      `:cost_list`, `:ward_cost_list`, `:loyalty_cost`, `:additional_cost`, and
      `:unless_action`.
    * **Colors, types, subtypes, counters, tokens, names, and timing:** `:color`,
      `:creature_type`, `:basic_land_type`, `:permanent_subtype`,
      `:planeswalker_subtype`, `:plural_subtype`, `:spell_subtype`,
      `:subtype_list`, `:living_swap_type`, `:cycling_type`, `:type_phrase`,
      `:creature_token_spec`, `:predefined_token`, `:counter_kind`,
      `:proper_name`, `:choice_kind`, `:step_name`, `:duration`,
      `:sentence_duration`, and `:turn_timing`.
    * **Keywords and protection:** `:keyword`, `:keyword_list`,
      `:player_keyword`, `:landwalk_keyword`, and `:protection_quality_list`.
    * **Subject-domain slots:** player, battlefield, stack, damage, static,
      enchant, mass, and graveyard subject slots backed by flat subject entries
      and `Preme.Templates.SubjectGrammar` (`:player_subject`, `:object_subject`,
      `:damage_subject`, `:static_singular`, `:static_plural`, `:enchant_filter`,
      `:gy_return_subject`, `:gy_exile_subject`, and related domain variants).
    * **Anaphoric, divided, and specialized targets:** `:anaphoric_subject`,
      `:plural_anaphoric_subject`, `:possessive_anaphoric_subject`,
      `:player_controlled_mass_subject`, `:divide_targets`,
      `:divide_creature_targets`, and `:prevention_target`.
    * **Conditions:** `:if_condition`, `:sentence_if_condition`,
      `:while_condition`, `:self_dies_condition`, `:static_condition`,
      `:self_condition`, `:self_as_long_as_condition`, `:activation_condition`,
      `:unless_condition`, and `:opponent_hand_condition`.
    * **Trigger, spell, card, permanent, damage, and zone filters:**
      `:permanent_trigger_filter`, `:sacrifice_trigger_filter`,
      `:sacrifice_plural_filter`, `:legendary_trigger_filter`, `:cast_player`,
      `:cast_spell_filter`, `:spell_filter`, `:spell_cost_filter`,
      `:hand_cast_spell_filter`, `:next_spell_cascade_filter`,
      `:sacrifice_player`, `:ability_source_filter`, `:card_filter`,
      `:hand_card_filter`, `:hand_cycling_card_filter`, `:hand_reveal_card`,
      `:search_card_filter`, `:look_reveal_card_filter`, `:choose_hand_card`,
      `:choose_hand_cards_plural`, `:gy_unearth_filter`, `:gy_encore_filter`,
      `:gy_card_types_scope`, `:sac_permanent_filter`, `:choose_own_permanent`,
      `:combat_creature_filter`, `:blocker_attacker_filter`,
      `:delayed_dies_filter`, `:copy_permanent_filter`, `:return_dest`,
      `:self_graveyard_redirect`, `:damage_source`, `:damage_recipient`,
      `:damage_kind`, `:prevention_subject`, `:prevention_damage_source`, and
      `:prevention_damage_recipient`.
    * **Recursive abilities and copy exceptions:** `:quoted_ability`,
      `:granted_ability`, `:token_ability`, `:station_body`, `:delayed_body`,
      `:reflexive_body`, and `:copy_exceptions`.

  ## Manifest introspection

  Uses `Preme.Templates.ClauseRecorder` to record parser and regex-fragment
  clauses at compile time and exports `manifest_tables/0` so
  `Preme.Templates.Manifest`, `Preme.Templates.ManifestGaps`,
  `Preme.Templates.Checker`, and `Preme.Templates.SubjectGrammar` read closed
  vocabularies directly from this module.
  """

  alias Preme.Characteristics
  alias Preme.ManaCost
  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes
  alias Preme.Templates.Instantiator
  alias Preme.Templates.Matcher
  alias Preme.Templates.Normalizer
  alias Preme.Templates.Normalizer.NormalizedAbility
  alias Preme.Templates.SubjectGrammar
  alias Preme.Templates.WordFilter

  # Record parser, validator, and regex-fragment clauses at compile time for
  # `Preme.Templates.Manifest` and `Preme.Templates.ManifestGaps` coverage checks.
  use Preme.Templates.ClauseRecorder,
    prefixes: ["parse_", "valid_"],
    functions: [
      :slot_regex_fragment,
      :emblem_permanent_only_ability?,
      :filter_references_permanent_self_or_attached?
    ]

  @slot_types [
    :pos_number,
    :number,
    :singular_one,
    :plural_number,
    :mana_symbol,
    :mana_symbols,
    :mana_cost,
    :cost_list,
    :ward_cost_list,
    :loyalty_cost,
    :mode_count,
    :color,
    :creature_type,
    :player_subject,
    :player_plural_subject,
    :player_singular_subject,
    :single_player_singular_subject,
    :object_subject,
    :plural_object_subject,
    :plural_creature_target_subject,
    :attached_creature_subject,
    :spell_subject,
    :damage_subject,
    :static_singular,
    :static_single_ref,
    :static_plural,
    :enchant_filter,
    :pt_mod,
    :duration,
    :keyword_list,
    :predefined_token,
    :counter_kind,
    :step_name,
    :permanent_trigger_filter,
    :if_condition,
    :self_dies_condition,
    :static_condition,
    :self_condition,
    :dynamic_value,
    :quoted_ability,
    :card_filter,
    :creature_token_spec,
    :type_phrase,
    :pt_set,
    :proper_name,
    :player_keyword,
    :granted_ability,
    :damage_source,
    :damage_recipient,
    :damage_kind,
    :prevention_subject,
    :prevention_target,
    :choice_kind,
    :ordinal,
    :spell_filter,
    :delayed_body,
    :spell_cost_filter,
    :additional_cost,
    :for_each_value,
    :mass_object_subject,
    :mass_creature_subject,
    :stack_object_subject,
    :keyword,
    :reflexive_body,
    :cast_player,
    :cast_spell_filter,
    :turn_timing,
    :gy_return_subject,
    :gy_exile_subject,
    :gy_exile_single_subject,
    :gy_cast_subject,
    :multi_target_object_subject,
    :anaphoric_subject,
    :plural_anaphoric_subject,
    :player_controlled_mass_subject,
    :possessive_anaphoric_subject,
    :return_dest,
    :permanent_subtype,
    :planeswalker_subtype,
    :plural_subtype,
    :spell_subtype,
    :copy_exceptions,
    :divide_targets,
    :divide_creature_targets,
    :mana_restriction,
    :subtype_list,
    :token_ability,
    :hand_card_filter,
    :mass_singular_subject,
    :mass_plural_subject,
    :gy_flashback_subject,
    :gy_mass_subject,
    :damageable_creature_subject,
    :while_condition,
    :search_card_filter,
    :sac_permanent_filter,
    :dynamic_pt_mod,
    :activation_condition,
    :self_graveyard_redirect,
    :unless_action,
    :sentence_duration,
    :unless_condition,
    :gy_exile_multi_subject,
    :basic_land_type,
    :self_as_long_as_condition,
    :landwalk_keyword,
    :cycling_mana_cost,
    :cycling_type,
    :gy_unearth_filter,
    :hand_cycling_card_filter,
    :protection_quality_list,
    :blocker_attacker_filter,
    :next_spell_cascade_filter,
    :choose_own_permanent,
    :choose_hand_card,
    :choose_hand_cards_plural,
    :combat_creature_filter,
    :delayed_dies_filter,
    :energy_amount,
    :gy_encore_filter,
    :opponent_hand_condition,
    :signed_x_pt_mod,
    :station_body,
    :hand_reveal_card,
    :x_mana_cost,
    :look_reveal_card_filter,
    :prevention_damage_source,
    :prevention_damage_recipient,
    :gy_card_types_scope,
    :sentence_if_condition,
    :ability_source_filter,
    :sacrifice_player,
    :sacrifice_trigger_filter,
    :living_swap_type,
    :sacrifice_plural_filter,
    :legendary_trigger_filter,
    :hand_cast_spell_filter,
    :copy_permanent_filter
  ]

  @colored_pred Preme.QualityPredicates.colored()
  @multicolored_pred Preme.QualityPredicates.multicolored()

  @cycling_type_card_types %{
    "Artifact" => :artifact,
    "Battle" => :battle,
    "Creature" => :creature,
    "Enchantment" => :enchantment,
    "Instant" => :instant,
    "Kindred" => :kindred,
    "Land" => :land,
    "Planeswalker" => :planeswalker,
    "Sorcery" => :sorcery
  }

  @discard_card_filter_types %{
    "artifact" => :artifact,
    "battle" => :battle,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "instant" => :instant,
    "kindred" => :kindred,
    "land" => :land,
    "planeswalker" => :planeswalker,
    "sorcery" => :sorcery
  }

  @protection_quality_map Map.merge(Preme.QualityPredicates.protection(), %{
                            "spells" => [:spell],
                            "tokens" => [:token],
                            "instant spells" => [{:and, [:spell, {:type, :instant}]}],
                            "sorcery spells" => [{:and, [:spell, {:type, :sorcery}]}],
                            "artifact spells" => [{:and, [:spell, {:type, :artifact}]}],
                            "creature spells" => [{:and, [:spell, {:type, :creature}]}],
                            "enchantment spells" => [{:and, [:spell, {:type, :enchantment}]}],
                            "planeswalker spells" => [{:and, [:spell, {:type, :planeswalker}]}],
                            "noncreature spells" => [{:and, [:spell, {:not, {:type, :creature}}]}],
                            "instant and sorcery spells" => [
                              {:and, [:spell, {:or, [{:type, :instant}, {:type, :sorcery}]}]}
                            ],
                            "artifact creatures" => [
                              {:and, [{:type, :artifact}, {:type, :creature}]}
                            ],
                            "legendary creatures" => [
                              {:and, [{:supertype, :legendary}, {:type, :creature}]}
                            ],
                            "snow permanents" => [{:and, [:permanent, {:supertype, :snow}]}]
                          })

  @slot_type_by_str Map.new(@slot_types, &{Atom.to_string(&1), &1})

  # Closed slots in recorded guard order. Each sample is a real accepted phrase.
  # Damage kind includes the trailing space because the next token follows it directly.
  @closed_slots [
    # CR 614.2 / CR 609.7 / CR 109.2: Closed damage-source phrases of replacement effects.
    {:damage_source, "a source you control",
     %{
       "a source you control" => {:controller, :you},
       "a creature you control" => {:and, [:permanent, {:type, :creature}, {:controller, :you}]}
     }},
    {:damage_recipient, "a permanent or player",
     %{
       "an opponent or a permanent an opponent controls" =>
         {:or, [:opponent, {:and, [:permanent, {:controller, :opponent}]}]},
       "a permanent or player" => {:or, [:player, :permanent]}
     }},
    # CR 510.2 / CR 120.2: combat damage, noncombat damage, or any damage.
    {:damage_kind, "combat ", %{"combat " => true, "noncombat " => false, "" => :any}},
    {:prevention_subject, "{SELF}",
     %{
       "other creatures you control" =>
         {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]},
       "{SELF}" => :self
     }},
    {:choice_kind, "creature type", %{"creature type" => :creature_type, "color" => :color}},
    {:ordinal, "second", %{"second" => 2, "third" => 3}},
    # CR 112.1 / CR 105.1: spell filters for delayed triggers on casting or spending mana.
    {:spell_filter, "an instant or sorcery spell",
     %{
       "an instant or sorcery spell" =>
         {:and, [:spell, {:or, [{:type, :instant}, {:type, :sorcery}]}]},
       "a red instant or sorcery spell" =>
         {:and, [:spell, {:color, :red}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}
     }},
    {:cast_player, "you cast",
     %{
       "you cast" => :you,
       "an opponent casts" => :opponent,
       "a player casts" => :any
     }},
    {:turn_timing, "during an opponent's turn",
     %{
       "during your turn" => :your_turn,
       "during an opponent's turn" => :opponents_turn
     }},
    {:return_dest, "your hand",
     %{
       "your hand" => :hand,
       "the battlefield" => :battlefield
     }},
    {:prevention_damage_source, "a red source",
     %{
       "a source" => :any,
       "a white source" => {:color, :white},
       "a blue source" => {:color, :blue},
       "a black source" => {:color, :black},
       "a red source" => {:color, :red},
       "a green source" => {:color, :green},
       "a source an opponent controls" => {:controller, :opponent},
       "an artifact" => {:and, [:permanent, {:type, :artifact}]},
       "a creature" => {:and, [:permanent, {:type, :creature}]}
     }},
    {:gy_card_types_scope, "all graveyards",
     %{
       "all graveyards" => :all_graveyards,
       "your graveyard" => :your_graveyard,
       "your opponents' graveyards" => :opponents_graveyards
     }},
    {:ability_source_filter, "an artifact source",
     %{
       "an artifact source" => {:type, :artifact},
       "a noncreature source" => {:not, {:type, :creature}},
       "an artifact or enchantment source" => {:or, [{:type, :artifact}, {:type, :enchantment}]}
     }},
    {:sacrifice_player, "you sacrifice",
     %{
       "you sacrifice" => :controller,
       "an opponent sacrifices" => :opponent,
       "a player sacrifices" => :any
     }},
    {:hand_cast_spell_filter, "a spell",
     %{
       "a spell" => :any,
       "an instant or sorcery spell" => {:or, [{:type, :instant}, {:type, :sorcery}]},
       "a noncreature spell" => {:not, {:type, :creature}}
     }}
  ]
  @closed_types Enum.map(@closed_slots, &elem(&1, 0))
  @closed_tables Map.new(@closed_slots, fn {type, _, values} -> {type, values} end)
  @closed_samples Map.new(@closed_slots, fn {type, sample, values} ->
                    {type, Map.fetch!(values, sample)}
                  end)

  @mana_symbol_map %{
    "{W}" => :W,
    "{U}" => :U,
    "{B}" => :B,
    "{R}" => :R,
    "{G}" => :G,
    "{C}" => :C
  }

  @plural_number_words %{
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

  @pos_number_words Map.put(@plural_number_words, "one", 1)
  @number_words Map.put(@pos_number_words, "zero", 0)

  @singular_one_words MapSet.new(["a", "an", "one", "1"])

  @predefined_token_map %{
    "Treasure" => :treasure,
    "Food" => :food,
    "Clue" => :clue,
    "Blood" => :blood,
    "Gold" => :gold,
    "Powerstone" => :powerstone,
    "Junk" => :junk,
    "Shard" => :shard,
    "Lander" => :lander,
    "Mutagen" => :mutagen,
    "Vibranium" => :vibranium,
    "Heartwood" => :heartwood,
    "Map" => :map
  }

  @counter_kind_set MapSet.new([
                      "+1/+1",
                      "-1/-1",
                      "stun",
                      "loyalty",
                      "fellowship",
                      "stash",
                      "bait",
                      "poison",
                      "revival",
                      "incubation",
                      "page",
                      "divinity",
                      "soul",
                      "wish"
                    ])

  @pt_counter_frag "(?:\\+(?:0|[1-9][0-9]*)\\/\\+(?:0|[1-9][0-9]*)|-(?:0|[1-9][0-9]*)\\/-(?:0|[1-9][0-9]*))"

  @counter_kind_frag @pt_counter_frag <> "|[a-z][a-z-]*"

  # CR 201.1 / CR 201.2: A card's name is printed text (always its English name, in any
  # printed language), so a proper name may carry any uppercase letter, not only ASCII ones.
  @proper_name_word "[\\p{Lu}][\\p{L}'’-]*"
  @proper_name_part @proper_name_word <>
                      "(?: (?:(?:of|the|and|in|on|to|for|from|a|an|at|by) )*" <>
                      @proper_name_word <> ")*"
  @proper_name_frag @proper_name_part <> "(?:, (?:the )?" <> @proper_name_part <> ")?"

  @duration_map %{
    "until end of turn" => :until_end_of_turn,
    "until the end of your next turn" => :until_end_of_your_next_turn,
    "this turn" => :until_end_of_turn
  }

  @sentence_duration_map %{
    "Until end of turn" => :until_end_of_turn,
    "Until the end of your next turn" => :until_end_of_your_next_turn
  }

  @plural_perm_noun_map %{
    "creatures" => {:and, [:permanent, {:type, :creature}]},
    "lands" => {:and, [:permanent, {:type, :land}]},
    "artifacts" => {:and, [:permanent, {:type, :artifact}]},
    "enchantments" => {:and, [:permanent, {:type, :enchantment}]},
    "permanents" => :permanent
  }

  @unless_action_map %{
    "sacrifices a nonland permanent of their choice" => %{
      option: :sacrifice,
      kind: :sacrifice,
      filter: :nonland_permanent,
      count: 1
    },
    "sacrifice a nonland permanent of their choice" => %{
      option: :sacrifice,
      kind: :sacrifice,
      filter: :nonland_permanent,
      count: 1
    },
    "sacrifices a creature of their choice" => %{
      option: :sacrifice,
      kind: :sacrifice,
      filter: {:and, [:permanent, {:type, :creature}]},
      count: 1
    },
    "sacrifice a creature of their choice" => %{
      option: :sacrifice,
      kind: :sacrifice,
      filter: {:and, [:permanent, {:type, :creature}]},
      count: 1
    },
    "discards a card" => %{
      option: :discard,
      kind: :discard,
      filter: :card,
      count: 1
    },
    "discard a card" => %{
      option: :discard,
      kind: :discard,
      filter: :card,
      count: 1
    }
  }

  @unless_condition_map %{
    "you attacked this turn" => {:attacked_this_turn, :controller}
  }

  @keyword_text_map %{
    "flying" => :flying,
    "reach" => :reach,
    "trample" => :trample,
    "vigilance" => :vigilance,
    "lifelink" => :lifelink,
    "deathtouch" => :deathtouch,
    "haste" => :haste,
    "menace" => :menace,
    "defender" => :defender,
    "indestructible" => :indestructible,
    "umbra armor" => :umbra_armor,
    "flash" => :flash,
    "first strike" => :first_strike,
    "double strike" => :double_strike,
    "hexproof" => :hexproof,
    "prowess" => :prowess,
    "changeling" => :changeling,
    "devoid" => :devoid,
    "plainswalk" => :plainswalk,
    "islandwalk" => :islandwalk,
    "swampwalk" => :swampwalk,
    "mountainwalk" => :mountainwalk,
    "forestwalk" => :forestwalk,
    "artifact landwalk" => :artifact_landwalk,
    "nonbasic landwalk" => :nonbasic_landwalk,
    "legendary landwalk" => :legendary_landwalk,
    "snow forestwalk" => :snow_forestwalk,
    "snow swampwalk" => :snow_swampwalk,
    "fear" => :fear,
    "shadow" => :shadow,
    "evolve" => :evolve,
    "mentor" => :mentor,
    "battle cry" => :battle_cry,
    "enlist" => :enlist,
    "sunburst" => :sunburst,
    "ravenous" => :ravenous,
    "myriad" => :myriad,
    "living weapon" => :living_weapon,
    "for mirrodin!" => :for_mirrodin,
    "exalted" => :exalted,
    "cascade" => :cascade,
    "storm" => :storm,
    "conspire" => :conspire,
    "shroud" => :shroud,
    "horsemanship" => :horsemanship,
    "flanking" => :flanking,
    "rebound" => :rebound,
    "wither" => :wither,
    "infect" => :infect,
    "persist" => :persist,
    "undying" => :undying,
    "intimidate" => :intimidate,
    "skulk" => :skulk,
    "unleash" => :unleash,
    "riot" => :riot,
    "split second" => :split_second,
    "fuse" => :fuse,
    "retrace" => :retrace,
    "jump-start" => :jump_start,
    "aftermath" => :aftermath
  }

  @landwalk_keyword_map %{
    "plainswalk" => :plainswalk,
    "islandwalk" => :islandwalk,
    "swampwalk" => :swampwalk,
    "mountainwalk" => :mountainwalk,
    "forestwalk" => :forestwalk,
    "artifact landwalk" => :artifact_landwalk,
    "nonbasic landwalk" => :nonbasic_landwalk,
    "legendary landwalk" => :legendary_landwalk,
    "snow forestwalk" => :snow_forestwalk,
    "snow swampwalk" => :snow_swampwalk
  }

  @step_name_map %{
    "upkeep" => :upkeep,
    "draw step" => :draw,
    "end step" => :end_step
  }

  # CR 305.6: The five basic land types.
  @basic_land_type_set MapSet.new(["Plains", "Island", "Swamp", "Mountain", "Forest"])

  @permanent_noun_map %{
    "artifact" => {:type, :artifact},
    "creature" => {:type, :creature},
    "enchantment" => {:type, :enchantment},
    "land" => {:type, :land},
    "planeswalker" => {:type, :planeswalker},
    "permanent" => nil
  }

  # Card-type phrases without an article or the word "card"; the template's own text
  # holds both ("{count:singular_one} {filter:card_filter} card", "an {what:card_filter} card").
  @card_filter_map %{
    "basic land" => {:and, [{:supertype, :basic}, {:type, :land}]},
    "basic plains" => {:and, [{:supertype, :basic}, {:subtype, "Plains"}]},
    "basic island" => {:and, [{:supertype, :basic}, {:subtype, "Island"}]},
    "basic swamp" => {:and, [{:supertype, :basic}, {:subtype, "Swamp"}]},
    "basic mountain" => {:and, [{:supertype, :basic}, {:subtype, "Mountain"}]},
    "basic forest" => {:and, [{:supertype, :basic}, {:subtype, "Forest"}]},
    "creature or land" => {:or, [{:type, :creature}, {:type, :land}]},
    "instant or sorcery" => {:or, [{:type, :instant}, {:type, :sorcery}]},
    "creature" => {:type, :creature},
    "instant" => {:type, :instant},
    "artifact" => {:type, :artifact},
    "land" => {:type, :land}
  }

  # Card-type phrases for "Each {filter} card in your hand has cycling {cost}." (CR 702.29a).
  @hand_cycling_card_filter_map %{
    "basic land" => {:and, [{:supertype, :basic}, {:type, :land}]},
    "creature or land" => {:or, [{:type, :creature}, {:type, :land}]},
    "instant or sorcery" => {:or, [{:type, :instant}, {:type, :sorcery}]},
    "creature" => {:type, :creature},
    "enchantment" => {:type, :enchantment},
    "sorcery" => {:type, :sorcery},
    "nonland" => {:not, {:type, :land}},
    "instant" => {:type, :instant},
    "artifact" => {:type, :artifact},
    "land" => {:type, :land}
  }

  @sac_permanent_filter_map %{
    "a land" => {:and, [:permanent, {:type, :land}, {:controller, :you}]},
    "another creature" => {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}
  }

  @dynamic_pt_mod_map %{
    "+X/+X" => {:x, :x}
  }

  @hand_card_filter_map %{
    "a noncreature, nonland card" =>
      {:and, [:card, {:not, {:type, :creature}}, {:not, {:type, :land}}]},
    "a nonland card" => {:and, [:card, {:not, {:type, :land}}]}
  }

  @card_color_map Map.new(Preme.ManaTypes.colors(), &{Atom.to_string(&1), &1})

  @mode_count_map %{
    "one" => 1,
    "two" => 2,
    "three" => 3,
    "four" => 4,
    "five" => 5
  }

  @dynamic_value_map %{
    "your life total" => {:life_total, :controller},
    "the amount of life you gained this turn" => {:life_gained_this_turn, :controller},
    "the number of attacking creatures" =>
      {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}},
    "the number of creatures you control" =>
      {:count,
       {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}},
    "the number of cards in your opponents' graveyards" =>
      {:count, {:objects_in, :opponents_graveyards, :card}},
    "the total power of creatures you control" =>
      {:sum_stat, :power,
       {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}},
    "the greatest power among other creatures you control" =>
      {:max_stat, :power,
       {:objects_in, :battlefield,
        {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}}},
    "the number of cards in your hand" => {:count, {:objects_in, :your_hand, :card}},
    "twice the number of cards in your hand" =>
      {:mul, 2, {:count, {:objects_in, :your_hand, :card}}},
    "the number of cards in that player's hand" =>
      {:count, {:objects_in, {:hand_of, {:anaphoric, :that_player}}, :card}},
    "the total number of instant and sorcery cards you own in exile and in your graveyard" =>
      {:add,
       {:count,
        {:objects_in, :your_graveyard,
         {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}},
       {:count,
        {:objects_in, :exile,
         {:and, [:card, {:owner, :you}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}}
  }

  @for_each_value_map %{
    "each attacking creature" =>
      {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}},
    "each creature card in your graveyard" =>
      {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}},
    "each instant and sorcery card in your graveyard" =>
      {:count,
       {:objects_in, :your_graveyard,
        {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}},
    "each card in your hand" => {:count, {:objects_in, :your_hand, :card}},
    "each creature card you own in exile and in your graveyard" =>
      {:add, {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}},
       {:count, {:objects_in, :exile, {:and, [:card, {:owner, :you}, {:type, :creature}]}}}}
  }

  @gy_encore_filter_map %{
    "artifact creature" => {:and, [{:type, :artifact}, {:type, :creature}]},
    "creature" => {:type, :creature}
  }

  @signed_x_pt_mod_map %{
    "+X/+X" => {:x, :x},
    "-X/-X" => {{:neg, :x}, {:neg, :x}},
    "+X/-X" => {:x, {:neg, :x}},
    "+X/+0" => {:x, 0},
    "+0/+X" => {0, :x},
    "-X/-0" => {{:neg, :x}, 0},
    "-0/-X" => {0, {:neg, :x}}
  }

  @placeholder_regex ~r/\{([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)\}/
  @backref_regex ~r/\{=([a-z][a-z0-9_]*)\}/
  @pattern_token_regex ~r/(\{(?:[a-z][a-z0-9_]*:[a-z][a-z0-9_]*|=[a-z][a-z0-9_]*)\})/

  # CR 205.2a card types a type phrase can name (lower case in rules text).
  @type_phrase_card_types %{
    "artifact" => :artifact,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "land" => :land,
    "planeswalker" => :planeswalker
  }

  @tp_color "(?:white|blue|black|red|green)"
  @tp_colors "(?:colorless|" <>
               @tp_color <>
               "(?:(?:, " <>
               @tp_color <> ")+, and " <> @tp_color <> "| and " <> @tp_color <> ")?)"
  @tp_subtype "(?:Time Lord|[A-Z][A-Za-z'’-]*)"
  @tp_subtypes @tp_subtype <> "(?: " <> @tp_subtype <> ")*"
  @tp_card_type "(?:artifact|creature|enchantment|land|planeswalker)"
  @tp_card_types @tp_card_type <> "(?: " <> @tp_card_type <> ")*"

  # CR 702.11c / CR 702.18a: keywords a player can have.
  @player_keyword_map %{"hexproof" => :hexproof, "shroud" => :shroud}

  # CR 114.4: abilities an emblem can have in the command zone.
  @emblem_ability_kinds [
    :static,
    :static_group,
    :triggered,
    :activated,
    :replacement,
    :prevention
  ]

  # CR 613.1f / CR 707.9b: abilities that can be granted to a permanent or added as a copy exception.
  @grantable_ability_kinds [
    :activated,
    :triggered,
    :static,
    :static_group,
    :keyword,
    :replacement,
    :prevention
  ]

  # Literal brace tokens allowed in template patterns alongside `{name:type}` and `{=name}`,
  # plus canonical mana-cost ordering regexes (generic before colored/hybrid, CR 202.1).
  @known_literal_brace_re ~r/\{(?:SELF|GRANTOR|[TWUBRGCSXE]|0|[1-9][0-9]*|2\/[WUBRG]|W\/[UBRG]|U\/[WBRG]|B\/[WURG]|R\/[WUBG]|G\/[WUBR])\}/
  @canonical_mana_cost_re ~r/\A(?:\{[1-9][0-9]*\})?(?:\{(?:[WUBRGCS]|2\/[WUBRG]|W\/[UBRG]|U\/[WBRG]|B\/[WURG]|R\/[WUBG]|G\/[WUBR])\})*\z/
  @canonical_mana_cost_x_re ~r/\A(?:\{X\})*(?:\{[1-9][0-9]*\})?(?:\{(?:[WUBRGCS]|2\/[WUBRG]|W\/[UBRG]|U\/[WBRG]|B\/[WURG]|R\/[WUBG]|G\/[WUBR])\})*\z/

  @doc """
  Returns the closed list of supported slot type atoms accepted in `{name:type}`
  template placeholders.
  """
  @spec slot_types() :: [atom()]
  def slot_types, do: @slot_types

  @doc """
  Returns the closed lookup tables, keyword/filter vocabularies, and canonical
  brace/mana regex sources used by `Preme.Templates.Slots`.

  Merges `@closed_tables` with the explicit vocabulary maps so
  `Preme.Templates.Manifest`, `Preme.Templates.ManifestGaps`,
  `Preme.Templates.Checker`, and `Preme.Templates.SubjectGrammar` inspect the
  slot parser's own tables directly.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      slot_types: @slot_types,
      literal_braces_regex: Regex.source(@known_literal_brace_re),
      canonical_mana_cost_regex: Regex.source(@canonical_mana_cost_re),
      canonical_mana_cost_x_regex: Regex.source(@canonical_mana_cost_x_re),
      mana_symbol: @mana_symbol_map,
      plural_number_words: @plural_number_words,
      pos_number_words: @pos_number_words,
      number_words: @number_words,
      singular_one_words: @singular_one_words |> MapSet.to_list() |> Enum.sort(),
      predefined_token: @predefined_token_map,
      counter_kinds: @counter_kind_set |> MapSet.to_list() |> Enum.sort(),
      duration: @duration_map,
      sentence_duration: @sentence_duration_map,
      plural_perm_noun: @plural_perm_noun_map,
      unless_action: @unless_action_map,
      unless_condition: @unless_condition_map,
      keyword_text: @keyword_text_map,
      landwalk_keyword: @landwalk_keyword_map,
      step_name: @step_name_map,
      basic_land_types: @basic_land_type_set |> MapSet.to_list() |> Enum.sort(),
      permanent_noun: @permanent_noun_map,
      card_filter: @card_filter_map,
      hand_cycling_card_filter: @hand_cycling_card_filter_map,
      cycling_type_card_types: @cycling_type_card_types,
      discard_card_filter_types: @discard_card_filter_types,
      protection_quality: @protection_quality_map,
      sac_permanent_filter: @sac_permanent_filter_map,
      dynamic_pt_mod: @dynamic_pt_mod_map,
      hand_card_filter: @hand_card_filter_map,
      card_color: @card_color_map,
      mode_count: @mode_count_map,
      dynamic_value: @dynamic_value_map,
      for_each_value: @for_each_value_map,
      type_phrase_card_types: @type_phrase_card_types,
      player_keyword: @player_keyword_map,
      emblem_ability_kinds: @emblem_ability_kinds,
      grantable_ability_kinds: @grantable_ability_kinds
    }
    |> Map.merge(@closed_tables)
  end

  @doc """
  Extracts declared `{name:type}` slots from `pattern` in declaration order.

  Known literal brace tokens (`{SELF}`, `{GRANTOR}`, `{T}`, mana symbols, and
  `{E}`) and `{=name}` backreferences are permitted; any other brace sequence is
  rejected.

  Returns `{:ok, [{name, type_atom}]}` or an error tuple:
    * `{:error, {:malformed_slot_placeholder, bad}}` — unrecognized braces remain
    * `{:error, {:duplicate_slot_name, name}}` — a slot name is declared twice
    * `{:error, {:unknown_slot_type, type_str}}` — `type_str` is not in `slot_types/0`
    * `{:error, {:unknown_backref_slot, name}}` — `{=name}` has no earlier `{name:type}`
  """
  @spec extract_slots(String.t()) :: {:ok, [{String.t(), atom()}]} | {:error, term()}
  def extract_slots(pattern) when is_binary(pattern) do
    stripped =
      pattern
      |> String.replace(@known_literal_brace_re, " ")
      |> String.replace(@placeholder_regex, " ")
      |> String.replace(@backref_regex, " ")

    if String.contains?(stripped, ["{", "}"]) do
      bad = Regex.scan(~r/\{[^}]*\}|[{}]/, stripped) |> List.flatten()
      {:error, {:malformed_slot_placeholder, bad}}
    else
      collect_slots(Regex.scan(@pattern_token_regex, pattern))
    end
  end

  defp collect_slots(matches) do
    case Enum.reduce_while(matches, {:ok, [], MapSet.new()}, &add_slot_match/2) do
      {:ok, slots, _seen} -> {:ok, slots}
      {:error, _} = err -> err
    end
  end

  defp add_slot_match([token | _], {:ok, acc, seen}) do
    case Regex.run(~r/\A\{([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)\}\z/, token) do
      [_, name, type_str] ->
        cond do
          MapSet.member?(seen, name) ->
            {:halt, {:error, {:duplicate_slot_name, name}}}

          not Map.has_key?(@slot_type_by_str, type_str) ->
            {:halt, {:error, {:unknown_slot_type, type_str}}}

          true ->
            type_atom = Map.fetch!(@slot_type_by_str, type_str)
            {:cont, {:ok, acc ++ [{name, type_atom}], MapSet.put(seen, name)}}
        end

      nil ->
        [_, name] = Regex.run(~r/\A\{=([a-z][a-z0-9_]*)\}\z/, token)

        if MapSet.member?(seen, name) do
          {:cont, {:ok, acc, seen}}
        else
          {:halt, {:error, {:unknown_backref_slot, name}}}
        end
    end
  end

  @doc """
  Extracts all unique `"$slot_name"` reference names from a raw YAML template
  structure (nested lists, maps, and strings).

  Bare `"$"` strings are ignored. Used by `Preme.Templates.Loader` and
  `Preme.Templates.Checker` to verify parity between pattern slot declarations
  and template IR, envelope, and target references.
  """
  @spec extract_refs(term()) :: [String.t()]
  def extract_refs(term) do
    term
    |> do_extract_refs([])
    |> Enum.uniq()
  end

  defp do_extract_refs("$" <> name, acc) when byte_size(name) > 0, do: [name | acc]

  defp do_extract_refs(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &do_extract_refs/2)
  end

  defp do_extract_refs(map, acc) when is_map(map) do
    Enum.reduce(Map.values(map), acc, &do_extract_refs/2)
  end

  defp do_extract_refs(_other, acc), do: acc

  @doc """
  Compiles a template `pattern` into a regex and slot metadata map.

  Each `{name:type}` placeholder becomes a named capture group `(?<slot_name>...)`
  built from `slot_regex_fragment/2`, and each `{=name}` becomes a case-insensitive
  backreference `(?i:\\k<slot_name>)`.

  ## Arguments

    * `pattern` — template pattern string containing literal text and slot tokens.
    * `subjects_by_domain` — either a bare `%{domain => entries}` subject map or a
      full `slot_ctx` map (`%{subjects: ..., keywords: ..., subject_parts: ...}`)
      used to expand subject-domain and keyword slot fragments.
    * `anchor_end?` — when `true` (default), anchors the full string (`\\A...\\z`);
      when `false` (prefixes and incremental clauses), anchors at the start and
      captures the remaining suffix in a trailing `(.*)` group.
    * `opts` — supports `:case_insensitive_initial?` (default `false`), which lets
      the first literal character of `pattern` match either case.

  ## Returns

    * `{:ok, %{regex: Regex.t(), required_words: [String.t()], slots: [{String.t(), atom()}], literal_len: non_neg_integer(), slot_count: non_neg_integer()}}`
      where `required_words` are extracted for `Preme.Templates.WordFilter`.
    * `{:error, reason}` if `extract_slots/1` fails or regex compilation fails
      (`{:regex_compile_error, pattern, reason}`).
  """
  @spec compile_pattern(String.t(), map(), boolean(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def compile_pattern(pattern, subjects_by_domain \\ %{}, anchor_end? \\ true, opts \\ [])
      when is_binary(pattern) do
    ci_initial? = Keyword.get(opts, :case_insensitive_initial?, false)

    with {:ok, slots} <- extract_slots(pattern) do
      parts = Regex.split(@pattern_token_regex, pattern, include_captures: true)

      {regex_parts, literal_len, _seen_non_empty?} =
        Enum.reduce(
          parts,
          {[], 0, false},
          &compile_pattern_part(&1, &2, subjects_by_domain, ci_initial?)
        )

      body = Enum.join(regex_parts, "")
      full_source = if anchor_end?, do: "\\A" <> body <> "\\z", else: "\\A" <> body <> "(.*)\\z"

      case Regex.compile(full_source, "su") do
        {:ok, regex} ->
          {:ok,
           %{
             regex: regex,
             required_words: required_words(parts, anchor_end?),
             slots: slots,
             literal_len: literal_len,
             slot_count: length(slots)
           }}

        {:error, reason} ->
          {:error, {:regex_compile_error, pattern, reason}}
      end
    end
  end

  defp required_words(parts, anchor_end?) do
    parts
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&if(Regex.match?(@pattern_token_regex, &1), do: :slot, else: {:literal, &1}))
    |> WordFilter.required_words(anchor_end?)
  end

  defp compile_pattern_part("", acc_state, _subjects_by_domain, _ci_initial?), do: acc_state

  defp compile_pattern_part(part, {acc, lit_len, seen?}, subjects_by_domain, ci_initial?) do
    cond do
      match = Regex.run(~r/^\{([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)\}$/, part) ->
        [_, name, type_str] = match
        type_atom = Map.fetch!(@slot_type_by_str, type_str)
        frag = slot_regex_fragment(type_atom, subjects_by_domain)
        {acc ++ ["(?<slot_" <> name <> ">" <> frag <> ")"], lit_len, true}

      match = Regex.run(~r/^\{=([a-z][a-z0-9_]*)\}$/, part) ->
        [_, name] = match
        {acc ++ ["(?i:\\k<slot_" <> name <> ">)"], lit_len, true}

      true ->
        escaped = escape_pattern_literal(part, ci_initial? and not seen?)
        {acc ++ [escaped], lit_len + String.length(part), true}
    end
  end

  defp escape_pattern_literal(part, true), do: subject_pattern_regex(part)
  defp escape_pattern_literal(part, false), do: Regex.escape(part)

  @doc """
  Parses and validates a captured string `raw` for slot `type`, returning
  `{:ok, ir_value}` or `{:error, reason}`.

  The third argument (`slot_ctx`) supplies optional lookup context required by
  domain-backed and recursive slots:

    * `:subjects` (or a bare `%{domain => entries}` map) and `:subject_parts` —
      used to resolve subject-domain slots against flat entries and
      `Preme.Templates.SubjectGrammar`, rejecting unmatched or ambiguous phrases.
    * `:keywords` — optional keyword vocabulary overriding `@keyword_text_map`.
    * `:library` — compiled template library required for recursive ability slots
      (`:quoted_ability`, `:granted_ability`, `:token_ability`, `:station_body`,
      `:delayed_body`, `:reflexive_body`, and ability-bearing `:copy_exceptions`).
    * `:delayed_trigger_event` and `:delayed_trigger_filter` — trigger scope
      forwarded to `Preme.Templates.Matcher.match_delayed_body/4` for
      `:delayed_body`.

  Some slots return intermediate descriptors rather than final IR terms (for
  example, target-allocating subject slots, `:divide_targets`, and
  `:player_controlled_mass_subject`), which `Preme.Templates.Matcher` rewrites
  when allocating positional target slots.
  """
  @spec parse_value(atom(), String.t(), map()) :: {:ok, term()} | {:error, term()}
  def parse_value(:pos_number, raw, _subjects) when is_binary(raw) do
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

  def parse_value(:number, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)
    lower = String.downcase(trimmed)

    cond do
      Map.has_key?(@number_words, lower) ->
        {:ok, Map.fetch!(@number_words, lower)}

      Regex.match?(~r/^(?:0|[1-9][0-9]*)$/, trimmed) ->
        {:ok, String.to_integer(trimmed)}

      true ->
        {:error, {:invalid_number, raw}}
    end
  end

  def parse_value(:singular_one, raw, _subjects) when is_binary(raw) do
    lower = raw |> String.trim() |> String.downcase()

    if MapSet.member?(@singular_one_words, lower) do
      {:ok, 1}
    else
      {:error, {:invalid_singular_one, raw}}
    end
  end

  def parse_value(:plural_number, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)
    lower = String.downcase(trimmed)

    cond do
      Map.has_key?(@plural_number_words, lower) ->
        {:ok, Map.fetch!(@plural_number_words, lower)}

      Regex.match?(~r/^[1-9][0-9]*$/, trimmed) ->
        n = String.to_integer(trimmed)
        if n >= 2, do: {:ok, n}, else: {:error, {:invalid_plural_number, raw}}

      true ->
        {:error, {:invalid_plural_number, raw}}
    end
  end

  def parse_value(:mana_symbol, raw, _subjects) when is_binary(raw) do
    case Map.fetch(@mana_symbol_map, String.trim(raw)) do
      {:ok, mt} -> {:ok, mt}
      :error -> {:error, {:invalid_mana_symbol, raw}}
    end
  end

  def parse_value(:mana_symbols, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed != "" and Regex.match?(~r/^(?:\{[WUBRGC]\})+$/, trimmed) do
      counts =
        Regex.scan(~r/\{[WUBRGC]\}/, trimmed)
        |> List.flatten()
        |> Enum.reduce(%{}, fn sym, acc ->
          mt = Map.fetch!(@mana_symbol_map, sym)
          Map.update(acc, mt, 1, &(&1 + 1))
        end)

      {:ok, counts}
    else
      {:error, {:invalid_mana_symbols, raw}}
    end
  end

  def parse_value(:mana_cost, raw, _subjects) when is_binary(raw) do
    parse_canonical_mana_cost(raw, @canonical_mana_cost_re)
  end

  def parse_value(:cost_list, raw, _subjects) when is_binary(raw) do
    parse_cost_element_list(raw, &parse_cost_element/1, :invalid_cost_list)
  end

  def parse_value(:ward_cost_list, raw, _subjects) when is_binary(raw) do
    parse_cost_element_list(raw, &parse_ward_cost_element/1, :invalid_ward_cost_list)
  end

  def parse_value(:loyalty_cost, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "0" ->
        {:ok, 0}

      match = Regex.run(~r/\A\+([1-9][0-9]*)\z/, trimmed) ->
        [_, n_str] = match
        {:ok, String.to_integer(n_str)}

      match = Regex.run(~r/\A[−-]([1-9][0-9]*)\z/u, trimmed) ->
        [_, n_str] = match
        {:ok, -String.to_integer(n_str)}

      true ->
        {:error, {:invalid_loyalty_cost, raw}}
    end
  end

  def parse_value(:mode_count, raw, _subjects) when is_binary(raw) do
    case Map.fetch(@mode_count_map, raw |> String.trim() |> String.downcase()) do
      {:ok, n} -> {:ok, n}
      :error -> {:error, {:invalid_mode_count, raw}}
    end
  end

  def parse_value(:color, raw, _subjects) when is_binary(raw) do
    case Map.fetch(@card_color_map, raw |> String.trim() |> String.downcase()) do
      {:ok, c} -> {:ok, c}
      :error -> {:error, {:invalid_color, raw}}
    end
  end

  def parse_value(:creature_type, raw, _subjects) when is_binary(raw) do
    canonical = raw |> String.trim() |> CreatureTypes.canonicalize()

    if CreatureTypes.member?(canonical) do
      {:ok, canonical}
    else
      {:error, {:invalid_creature_type, raw}}
    end
  end

  def parse_value(:basic_land_type, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)

    if MapSet.member?(@basic_land_type_set, trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_basic_land_type, raw}}
    end
  end

  def parse_value(:player_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:player_subject, raw, slot_ctx)
  end

  def parse_value(:player_plural_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:player_plural_subject, raw, slot_ctx)
  end

  def parse_value(:player_singular_subject, raw, slot_ctx) when is_binary(raw) do
    case String.downcase(String.trim(raw)) do
      "each opponent with no cards in hand" ->
        {:ok, {:players_matching, :opponent, {:zone_count_cmp, :hand, :eq, 0}}}

      _ ->
        match_subject_slot(:player_singular_subject, raw, slot_ctx)
    end
  end

  def parse_value(:single_player_singular_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:single_player_singular_subject, raw, slot_ctx)
  end

  def parse_value(:object_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:object_subject, raw, slot_ctx)
  end

  def parse_value(:plural_object_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:plural_object_subject, raw, slot_ctx)
  end

  def parse_value(:plural_creature_target_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:plural_creature_target_subject, raw, slot_ctx)
  end

  def parse_value(:attached_creature_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:attached_creature_subject, raw, slot_ctx)
  end

  def parse_value(:spell_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:spell_subject, raw, slot_ctx)
  end

  def parse_value(:damage_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:damage_subject, raw, slot_ctx)
  end

  def parse_value(:prevention_target, raw, slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "{SELF}" ->
        {:ok, :self}

      it when it in ["it", "It"] ->
        {:ok, {:anaphoric, :it}}

      _ ->
        case match_subject_slot(:damage_subject, raw, slot_ctx) do
          {:ok, {:objects_in, _, _}} -> {:error, {:invalid_prevention_target, raw}}
          other -> other
        end
    end
  end

  def parse_value(:static_singular, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:static_singular, raw, slot_ctx)
  end

  def parse_value(:static_single_ref, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:static_single_ref, raw, slot_ctx)
  end

  def parse_value(:static_plural, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:static_plural, raw, slot_ctx)
  end

  def parse_value(:enchant_filter, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:enchant_filter, raw, slot_ctx)
  end

  def parse_value(:pt_mod, raw, _subjects) when is_binary(raw) do
    case Regex.run(~r/\A([+-](?:0|[1-9][0-9]*))\/([+-](?:0|[1-9][0-9]*))\z/, String.trim(raw)) do
      [_, dp_str, dt_str] ->
        {:ok, {String.to_integer(dp_str), String.to_integer(dt_str)}}

      _ ->
        {:error, {:invalid_pt_mod, raw}}
    end
  end

  def parse_value(:duration, raw, _subjects) when is_binary(raw) do
    case Map.fetch(@duration_map, String.downcase(String.trim(raw))) do
      {:ok, dur} -> {:ok, dur}
      :error -> {:error, {:invalid_duration, raw}}
    end
  end

  def parse_value(:keyword_list, raw, slot_ctx) when is_binary(raw) do
    # CR 702.88a: Rebound is a spell-only keyword and cannot be granted to permanents.
    kw_lookup = Map.delete(keyword_lookup_map(slot_ctx), "rebound")
    trimmed = String.trim(raw)

    # Try a standalone "protection from ..." phrase first so internal "and" in qualities
    # like "instant and sorcery spells" is not split as a keyword-list conjunction.
    with [_, qual_raw] <- Regex.run(~r/\Aprotection from (.+)\z/i, trimmed),
         {:ok, preds} <- parse_value(:protection_quality_list, qual_raw, %{}) do
      {:ok, Enum.map(preds, &{:protection, &1})}
    else
      _ ->
        case split_keyword_english_list(trimmed) do
          {:ok, items} -> parse_unique_keywords(items, kw_lookup, raw)
          :error -> {:error, {:invalid_keyword_list, raw}}
        end
    end
  end

  def parse_value(:predefined_token, raw, _subjects) when is_binary(raw) do
    case Map.fetch(@predefined_token_map, String.trim(raw)) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:invalid_predefined_token, raw}}
    end
  end

  def parse_value(:counter_kind, raw, _subjects) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Characteristics.valid_counter_kind_slot?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_counter_kind, raw}}
    end
  end

  def parse_value(:step_name, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@step_name_map, raw |> String.trim() |> String.downcase()) do
      {:ok, step} -> {:ok, step}
      :error -> {:error, {:invalid_step_name, raw}}
    end
  end

  def parse_value(:permanent_trigger_filter, raw, slot_ctx) when is_binary(raw) do
    parse_permanent_trigger_filter(String.trim(raw), raw, slot_ctx)
  end

  def parse_value(:if_condition, raw, _slot_ctx) when is_binary(raw) do
    parse_if_condition(String.trim(raw), raw)
  end

  def parse_value(:while_condition, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Regex.run(~r/^you control a creature with power ([1-9][0-9]*) or greater$/, trimmed) do
      [_, n_str] ->
        n = String.to_integer(n_str)

        {:ok,
         {:exists,
          {:objects_in, :battlefield,
           {:and,
            [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]}}}}

      _ ->
        {:error, {:invalid_while_condition, raw}}
    end
  end

  def parse_value(:self_dies_condition, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Regex.run(~r/^if it wasn't an? (Time Lord|[A-Z][A-Za-z'’-]*)$/u, trimmed) do
      [_, subtype] ->
        if CreatureTypes.member?(subtype),
          do: {:ok, {:not, {:lki_matches, :self, {:subtype, subtype}}}},
          else: {:error, {:unknown_creature_type_in_condition, subtype}}

      _ ->
        {:error, {:invalid_self_dies_condition, raw}}
    end
  end

  def parse_value(:static_condition, raw, _slot_ctx) when is_binary(raw) do
    parse_static_condition(String.trim(raw), raw)
  end

  # A condition whose subject is the source itself, written after "{SELF}" ("As long as
  # {SELF} has three or more +1/+1 counters on it, it has ..." or "{SELF} has indestructible
  # as long as it has a divinity counter on it."), so a following "it" can only mean `:self`.
  def parse_value(:self_condition, raw, slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      match =
          Regex.run(
            Regex.compile!("^has (a|an|one|1) (" <> @counter_kind_frag <> ") counter on it$"),
            trimmed
          ) ->
        [_, _one, kind_raw] = match

        with {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
          {:ok, {:cmp, :gte, {:object_stat, {:counters, kind}, :self}, 1}}
        end

      String.starts_with?(trimmed, "has ") ->
        parse_value(:static_condition, "{SELF} " <> trimmed, slot_ctx)

      true ->
        {:error, {:invalid_self_condition, raw}}
    end
  end

  def parse_value(:self_as_long_as_condition, raw, slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "it's attacking" ->
        {:ok, {:matches, :self, :attacking}}

      String.starts_with?(trimmed, "it ") ->
        parse_value(:self_condition, String.replace_prefix(trimmed, "it ", ""), slot_ctx)

      true ->
        {:error, {:invalid_self_as_long_as_condition, raw}}
    end
  end

  def parse_value(:dynamic_value, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "{SELF}'s power" ->
        {:ok, {:object_stat, :power, :self}}

      trimmed == "the amount of {S} spent to cast {SELF}" ->
        {:ok, :snow_mana_spent}

      match =
          Regex.run(
            Regex.compile!(
              "^the number of other creatures you control named (" <> @proper_name_frag <> ")$",
              "u"
            ),
            trimmed
          ) ->
        [_, name] = match

        {:ok,
         {:count,
          {:objects_in, :battlefield,
           {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}, {:name, name}]}}}}

      match = Regex.run(~r/^the number of (Time Lords|[A-Z][A-Za-z'’-]*) you control$/u, trimmed) ->
        [_, plural_sub] = match

        with {:ok, sub} <- parse_value(:plural_subtype, plural_sub, %{}) do
          {:ok,
           {:count,
            {:objects_in, :battlefield,
             {:and, [:permanent, {:subtype, sub}, {:controller, :you}]}}}}
        end

      true ->
        case Map.fetch(@dynamic_value_map, String.downcase(trimmed)) do
          {:ok, expr} -> {:ok, expr}
          :error -> {:error, {:invalid_dynamic_value, raw}}
        end
    end
  end

  def parse_value(:quoted_ability, raw, %{library: library}) when is_binary(raw) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:error, {:empty_quoted_ability, raw}}
    else
      matches = quoted_ability_matches(library, trimmed)

      case matches do
        [{compiled, _meta}] ->
          {:ok, stamp_command_source_zones(compiled)}

        [] ->
          {:error, {:unsupported_quoted_ability, trimmed}}

        _ ->
          {:error, {:ambiguous_quoted_ability, trimmed, length(matches)}}
      end
    end
  end

  def parse_value(:quoted_ability, raw, _slot_ctx) do
    {:error, {:missing_library_for_quoted_ability, raw}}
  end

  def parse_value(:card_filter, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@card_filter_map, raw |> String.trim() |> String.downcase()) do
      {:ok, pred} -> {:ok, pred}
      :error -> {:error, {:invalid_card_filter, raw}}
    end
  end

  def parse_value(:creature_token_spec, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Regex.run(
           ~r/^(0|[1-9][0-9]*)\/(0|[1-9][0-9]*) (colorless|(?:white|blue|black|red|green)(?:(?:, (?:white|blue|black|red|green))+, and (?:white|blue|black|red|green)| and (?:white|blue|black|red|green))?) ((?:Time Lord|[A-Z][A-Za-z'’-]*)(?: (?:Time Lord|[A-Z][A-Za-z'’-]*))*)(?: ((?:artifact|enchantment|land)(?: (?:artifact|enchantment|land))*))?$/u,
           trimmed
         ) do
      [_, p_str, t_str, color_str, sub_str] ->
        build_creature_token_spec(p_str, t_str, color_str, sub_str, "", raw)

      [_, p_str, t_str, color_str, sub_str, extra_str] ->
        build_creature_token_spec(p_str, t_str, color_str, sub_str, extra_str, raw)

      _ ->
        {:error, {:invalid_creature_token_spec, raw}}
    end
  end

  # A type phrase such as "a black Skeleton creature", "a colorless land", "a 3/3 creature",
  # or "a Werewolf". Omitted components stay absent (`nil` colors/P/T, `[]` lists) so
  # continuous effects leave unspecified characteristics unchanged.
  def parse_value(:type_phrase, raw, _slot_ctx) when is_binary(raw) do
    rx =
      Regex.compile!(
        "\\A(?:a|an) (?:(0|[1-9][0-9]*)/(0|[1-9][0-9]*) )?(?:(" <>
          @tp_colors <>
          ") )?(?:(" <>
          @tp_subtypes <> ")(?: (" <> @tp_card_types <> "))?|(" <> @tp_card_types <> "))\\z",
        "u"
      )

    case Regex.run(rx, String.trim(raw)) do
      nil -> {:error, {:invalid_type_phrase, raw}}
      captures -> decode_type_phrase_captures(captures, raw)
    end
  end

  def parse_value(:pt_set, raw, _slot_ctx) when is_binary(raw) do
    case Regex.run(~r/\A(0|[1-9][0-9]*)\/(0|[1-9][0-9]*)\z/, String.trim(raw)) do
      [_, p, t] -> {:ok, {String.to_integer(p), String.to_integer(t)}}
      _ -> {:error, {:invalid_pt_set, raw}}
    end
  end

  def parse_value(:proper_name, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Regex.match?(Regex.compile!("\\A" <> @proper_name_frag <> "\\z", "u"), trimmed),
      do: {:ok, trimmed},
      else: {:error, {:invalid_proper_name, raw}}
  end

  def parse_value(:player_keyword, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@player_keyword_map, raw |> String.trim() |> String.downcase()) do
      {:ok, kw} -> {:ok, kw}
      :error -> {:error, {:invalid_player_keyword, raw}}
    end
  end

  # A quoted ability granted to a permanent (CR 613.1f), matched recursively. Rules
  # text omits the final period inside such quotes ("{T}: Add {C}"), so it is added.
  # Bracketed loyalty costs ("[0]: ...", "[−12]: ...") are normalized to "0: ...".
  def parse_value(:granted_ability, raw, %{library: library}) when is_binary(raw) do
    trimmed = String.trim(raw)

    case match_granted_ability_with_meta(library, trimmed) do
      {:ok, compiled, _meta} -> {:ok, compiled}
      {:error, _} = err -> err
    end
  end

  def parse_value(:granted_ability, raw, _slot_ctx),
    do: {:error, {:missing_library_for_granted_ability, raw}}

  # CR 603.7: the body of a delayed triggered ability, compiled in its own target scope.
  def parse_value(:delayed_body, raw, %{library: library} = slot_ctx) when is_binary(raw) do
    event = Map.get(slot_ctx, :delayed_trigger_event, :cast_spell)
    filter = Map.get(slot_ctx, :delayed_trigger_filter, :any)
    Matcher.match_delayed_body(library, String.trim(raw), event, filter)
  end

  def parse_value(:delayed_body, raw, _slot_ctx),
    do: {:error, {:missing_library_for_delayed_body, raw}}

  # CR 603.12: the body of a reflexive triggered ability, compiled in its own target scope.
  def parse_value(:reflexive_body, raw, %{library: library}) when is_binary(raw) do
    Matcher.match_reflexive_body(library, String.trim(raw))
  end

  def parse_value(:reflexive_body, raw, _slot_ctx),
    do: {:error, {:missing_library_for_reflexive_body, raw}}

  def parse_value(:spell_cost_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_spell_cost_filter(String.trim(raw), raw)
  end

  def parse_value(:living_swap_type, raw, _slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "artifact" -> {:ok, :artifact}
      "creature" -> {:ok, :creature}
      "enchantment" -> {:ok, :enchantment}
      "land" -> {:ok, :land}
      "planeswalker" -> {:ok, :planeswalker}
      _ -> {:error, {:invalid_living_swap_type, raw}}
    end
  end

  def parse_value(:additional_cost, raw, _slot_ctx) when is_binary(raw) do
    parse_additional_cost_phrase(String.trim(raw), raw)
  end

  def parse_value(:for_each_value, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      match = Regex.run(~r/^each attacking (Time Lord|[A-Z][A-Za-z'’-]*) you control$/u, trimmed) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok,
           {:count,
            {:objects_in, :battlefield,
             {:and, [:permanent, {:subtype, st}, {:controller, :you}, :attacking]}}}}
        else
          {:error, {:invalid_for_each_value, raw}}
        end

      match =
          Regex.run(
            ~r/^each (artifact|creature|enchantment|land|planeswalker|permanent) you control$/,
            trimmed
          ) ->
        [_, noun] = match

        pred =
          case Map.fetch!(@permanent_noun_map, noun) do
            nil -> {:and, [:permanent, {:controller, :you}]}
            type_pred -> {:and, [:permanent, type_pred, {:controller, :you}]}
          end

        {:ok, {:count, {:objects_in, :battlefield, pred}}}

      true ->
        case Map.fetch(@for_each_value_map, String.downcase(trimmed)) do
          {:ok, expr} -> {:ok, expr}
          :error -> {:error, {:invalid_for_each_value, raw}}
        end
    end
  end

  def parse_value(:mass_object_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:mass_object_subject, raw, slot_ctx)
  end

  def parse_value(:mass_creature_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:mass_creature_subject, raw, slot_ctx)
  end

  def parse_value(:stack_object_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:stack_object_subject, raw, slot_ctx)
  end

  def parse_value(:keyword, raw, slot_ctx) when is_binary(raw) do
    kw_lookup = keyword_lookup_map(slot_ctx)
    norm = raw |> String.trim() |> String.downcase()

    case norm do
      "toxic" ->
        {:ok, :toxic}

      "backup" ->
        {:ok, :backup}

      _ ->
        case Map.fetch(kw_lookup, norm) do
          {:ok, atom} -> {:ok, atom}
          :error -> {:error, {:invalid_keyword, raw}}
        end
    end
  end

  def parse_value(:gy_return_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_return_subject, raw, slot_ctx)
  end

  def parse_value(:gy_exile_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_exile_subject, raw, slot_ctx)
  end

  def parse_value(:gy_exile_single_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_exile_single_subject, raw, slot_ctx)
  end

  def parse_value(:gy_exile_multi_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_exile_multi_subject, raw, slot_ctx)
  end

  def parse_value(:multi_target_object_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:multi_target_object_subject, raw, slot_ctx)
  end

  def parse_value(:gy_cast_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_cast_subject, raw, slot_ctx)
  end

  def parse_value(:anaphoric_subject, raw, _slot_ctx) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "it" -> {:ok, {:anaphoric, :it}}
      "that creature" -> {:ok, {:anaphoric, :that_creature}}
      "that permanent" -> {:ok, {:anaphoric, :that_permanent}}
      _ -> {:error, {:invalid_anaphoric_subject, raw}}
    end
  end

  def parse_value(:plural_anaphoric_subject, raw, _slot_ctx) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "those creatures" -> {:ok, {:anaphoric, :those_creatures}}
      "those permanents" -> {:ok, {:anaphoric, :those_permanents}}
      "they" -> {:ok, {:anaphoric, :they}}
      _ -> {:error, {:invalid_plural_anaphoric_subject, raw}}
    end
  end

  def parse_value(:player_controlled_mass_subject, raw, _slot_ctx) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "lands target player controls" ->
        {:ok, {:player_controlled_mass, {:type, :land}, :player}}

      "creatures target player controls" ->
        {:ok, {:player_controlled_mass, {:type, :creature}, :player}}

      _ ->
        {:error, {:invalid_player_controlled_mass_subject, raw}}
    end
  end

  def parse_value(:possessive_anaphoric_subject, raw, _slot_ctx) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "its" -> {:ok, {:anaphoric, :it}}
      _ -> {:error, {:invalid_possessive_anaphoric_subject, raw}}
    end
  end

  def parse_value(:permanent_subtype, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Subtypes.permanent_subtype?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_permanent_subtype, raw}}
    end
  end

  def parse_value(:planeswalker_subtype, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Subtypes.planeswalker_subtype?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_planeswalker_subtype, raw}}
    end
  end

  def parse_value(:plural_subtype, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Subtypes.singularize_permanent_subtype(trimmed) do
      {:ok, singular} -> {:ok, singular}
      :error -> {:error, {:invalid_plural_subtype, raw}}
    end
  end

  def parse_value(:spell_subtype, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Subtypes.spell_subtype?(trimmed) do
      {:ok, trimmed}
    else
      {:error, {:invalid_spell_subtype, raw}}
    end
  end

  def parse_value(:copy_exceptions, raw, slot_ctx) when is_binary(raw) do
    case parse_copy_exceptions_with_trace(raw, slot_ctx) do
      {:ok, val, _trace} -> {:ok, val}
      {:error, _} = err -> err
    end
  end

  def parse_value(:divide_targets, raw, _slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "any number of target creatures and/or planeswalkers" ->
        {:ok,
         {:target_spec, {:and, [:permanent, {:or, [{:type, :creature}, {:type, :planeswalker}]}]},
          {:range, 0, :infinity}}}

      "one, two, or three target creatures" ->
        {:ok, {:target_spec, {:and, [:permanent, {:type, :creature}]}, {:range, 1, 3}}}

      _ ->
        {:error, {:invalid_divide_targets, raw}}
    end
  end

  def parse_value(:divide_creature_targets, raw, _slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "one, two, or three target creatures" ->
        {:ok, {:target_spec, {:and, [:permanent, {:type, :creature}]}, {:range, 1, 3}}}

      _ ->
        {:error, {:invalid_divide_creature_targets, raw}}
    end
  end

  def parse_value(:mana_restriction, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "a creature spell" ->
        {:ok, {:and, [:spell, {:type, :creature}]}}

      trimmed == "a spell with devoid" ->
        {:ok, {:and, [:spell, {:keyword, :devoid}]}}

      match = Regex.run(~r/\Aan? (Time Lord|[A-Z][A-Za-z'’-]*) creature spell\z/u, trimmed) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok, {:and, [:spell, {:type, :creature}, {:subtype, st}]}}
        else
          {:error, {:invalid_mana_restriction, raw}}
        end

      match = Regex.run(~r/\Aan? (Time Lord|[A-Z][A-Za-z'’-]*) spell\z/u, trimmed) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok, {:and, [:spell, {:subtype, st}]}}
        else
          {:error, {:invalid_mana_restriction, raw}}
        end

      true ->
        {:error, {:invalid_mana_restriction, raw}}
    end
  end

  def parse_value(:landwalk_keyword, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@landwalk_keyword_map, String.downcase(String.trim(raw))) do
      {:ok, atom} -> {:ok, atom}
      :error -> {:error, {:invalid_landwalk_keyword, raw}}
    end
  end

  def parse_value(:cycling_mana_cost, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "{0}" ->
        {:ok, %{}}

      Regex.match?(
        ~r/\A(?:\{[1-9][0-9]*\})?(?:\{(?:[WUBRGCS]|2\/[WUBRG]|W\/U|W\/B|U\/B|U\/R|B\/R|B\/G|R\/G|R\/W|G\/W|G\/U)\})*\z/,
        trimmed
      ) and trimmed != "" ->
        ManaCost.parse(trimmed)

      true ->
        {:error, {:invalid_cycling_mana_cost, raw}}
    end
  end

  def parse_value(:x_mana_cost, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    if Regex.match?(
         ~r/\A(?:\{X\})+(?:\{[1-9][0-9]*\})?(?:\{(?:[WUBRGCS]|2\/[WUBRG]|W\/U|W\/B|U\/B|U\/R|B\/R|B\/G|R\/G|R\/W|G\/W|G\/U)\})*\z/,
         trimmed
       ) do
      case ManaCost.parse(trimmed) do
        {:ok, %{X: x} = cost} when is_integer(x) and x >= 1 -> {:ok, cost}
        _ -> {:error, {:invalid_x_mana_cost, raw}}
      end
    else
      {:error, {:invalid_x_mana_cost, raw}}
    end
  end

  def parse_value(:look_reveal_card_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_look_reveal_card_filter(String.trim(raw), raw)
  end

  def parse_value(:cycling_type, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "Basic land" ->
        {:ok, {:and, [:card, {:supertype, :basic}, {:type, :land}]}}

      Map.has_key?(@cycling_type_card_types, trimmed) ->
        {:ok, {:and, [:card, {:type, Map.fetch!(@cycling_type_card_types, trimmed)}]}}

      Subtypes.permanent_subtype?(trimmed) or Subtypes.spell_subtype?(trimmed) ->
        {:ok, {:and, [:card, {:subtype, trimmed}]}}

      true ->
        {:error, {:invalid_cycling_type, raw}}
    end
  end

  def parse_value(:gy_unearth_filter, raw, _slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "creature" -> {:ok, {:type, :creature}}
      "artifact" -> {:ok, {:type, :artifact}}
      "artifact creature" -> {:ok, {:and, [{:type, :artifact}, {:type, :creature}]}}
      "nonland" -> {:ok, {:not, {:type, :land}}}
      _ -> {:error, {:invalid_gy_unearth_filter, raw}}
    end
  end

  def parse_value(:hand_cycling_card_filter, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@hand_cycling_card_filter_map, raw |> String.trim() |> String.downcase()) do
      {:ok, pred} -> {:ok, pred}
      :error -> {:error, {:invalid_hand_cycling_card_filter, raw}}
    end
  end

  # CR 702.16a / CR 702.16g–h: Protection quality list ("red", "black and from green",
  # "white, from blue, and from black", "each color", "Goblins", "instant spells and from
  # sorcery spells"). Explicitly excludes "everything" to preserve CR 702.16j separation.
  def parse_value(:protection_quality_list, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case split_protection_quality_list(trimmed) do
      {:ok, items} -> parse_protection_quality_items(items, raw)
      :error -> {:error, {:invalid_protection_quality_list, raw}}
    end
  end

  def parse_value(:blocker_attacker_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_blocker_attacker_filter(String.trim(raw), raw)
  end

  def parse_value(:next_spell_cascade_filter, raw, _slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "creature" -> {:ok, {:and, [:spell, {:type, :creature}]}}
      "noncreature" -> {:ok, {:and, [:spell, {:not, {:type, :creature}}]}}
      _ -> {:error, {:invalid_next_spell_cascade_filter, raw}}
    end
  end

  def parse_value(:choose_own_permanent, raw, _slot_ctx) when is_binary(raw) do
    parse_choose_own_permanent(String.trim(raw), raw)
  end

  def parse_value(:choose_hand_card, raw, _slot_ctx) when is_binary(raw) do
    parse_choose_hand_card(String.trim(raw), raw)
  end

  def parse_value(:choose_hand_cards_plural, raw, _slot_ctx) when is_binary(raw) do
    parse_choose_hand_cards_plural(String.trim(raw), raw)
  end

  def parse_value(:combat_creature_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_combat_creature_filter(String.trim(raw), raw)
  end

  def parse_value(:delayed_dies_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_delayed_dies_filter(String.trim(raw), raw)
  end

  def parse_value(:subtype_list, raw, _slot_ctx) when is_binary(raw) do
    CreatureTypes.parse_list(String.trim(raw))
  end

  def parse_value(:token_ability, raw, %{library: library}) when is_binary(raw) do
    trimmed = String.trim(raw)

    case match_token_ability_with_meta(library, trimmed) do
      {:ok, compiled_list, _meta} -> {:ok, compiled_list}
      {:error, _} = err -> err
    end
  end

  def parse_value(:token_ability, raw, _slot_ctx),
    do: {:error, {:missing_library_for_token_ability, raw}}

  def parse_value(:station_body, raw, %{library: library}) when is_binary(raw) do
    trimmed = String.trim(raw)

    case match_station_body_with_meta(library, trimmed) do
      {:ok, compiled_list, _meta} -> {:ok, compiled_list}
      {:error, _} = err -> err
    end
  end

  def parse_value(:station_body, raw, _slot_ctx),
    do: {:error, {:missing_library_for_station_body, raw}}

  def parse_value(:hand_reveal_card, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      match =
          Regex.run(
            ~r/\A(?:a|an) (Plains|Island|Swamp|Mountain|Forest) or (Plains|Island|Swamp|Mountain|Forest)\z/,
            trimmed
          ) ->
        [_, st1, st2] = match

        if st1 != st2 do
          {:ok, {:or, [{:subtype, st1}, {:subtype, st2}]}}
        else
          {:error, {:duplicate_subtype_in_hand_reveal_card, raw}}
        end

      match = Regex.run(~r/\A(?:a|an) (Time Lord|[A-Z][A-Za-z'’-]*)\z/u, trimmed) ->
        [_, st] = match

        if Subtypes.permanent_subtype?(st) do
          {:ok, {:subtype, st}}
        else
          {:error, {:invalid_hand_reveal_card, raw}}
        end

      true ->
        {:error, {:invalid_hand_reveal_card, raw}}
    end
  end

  def parse_value(:hand_card_filter, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@hand_card_filter_map, raw |> String.trim() |> String.downcase()) do
      {:ok, pred} -> {:ok, pred}
      :error -> {:error, {:invalid_hand_card_filter, raw}}
    end
  end

  def parse_value(:mass_singular_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:mass_singular_subject, raw, slot_ctx)
  end

  def parse_value(:mass_plural_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:mass_plural_subject, raw, slot_ctx)
  end

  def parse_value(:gy_flashback_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_flashback_subject, raw, slot_ctx)
  end

  def parse_value(:gy_mass_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:gy_mass_subject, raw, slot_ctx)
  end

  def parse_value(:search_card_filter, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      match = Regex.run(~r/^an instant or sorcery card with mana value ([1-9][0-9]*)$/, trimmed) ->
        [_, n_str] = match
        n = String.to_integer(n_str)
        {:ok, {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}, {:mana_value_eq, n}]}}

      match = Regex.run(~r/^a creature card with mana value ([1-9][0-9]*) or greater$/, trimmed) ->
        [_, n_str] = match
        n = String.to_integer(n_str)
        {:ok, {:and, [:card, {:type, :creature}, {:mana_value_cmp, :gte, n}]}}

      true ->
        {:error, {:invalid_search_card_filter, raw}}
    end
  end

  def parse_value(:self_graveyard_redirect, "exile it", _), do: {:ok, {:redirect, :exile}}

  def parse_value(
        :self_graveyard_redirect,
        "reveal {SELF} and shuffle it into its owner's library",
        _
      ),
      do: {:ok, {:redirect, :owner_library, %{reveal?: true, shuffle?: true}}}

  def parse_value(:self_graveyard_redirect, other, _),
    do: {:error, {:invalid_self_graveyard_redirect, other}}

  def parse_value(:activation_condition, raw, _slot_ctx) when is_binary(raw) do
    parse_activation_condition(String.trim(raw), raw)
  end

  def parse_value(:unless_action, raw, _slot_ctx) when is_binary(raw) do
    parse_unless_action(String.trim(raw), raw)
  end

  def parse_value(:sentence_duration, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@sentence_duration_map, String.trim(raw)) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {:invalid_sentence_duration, raw}}
    end
  end

  def parse_value(:unless_condition, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    case Map.fetch(@unless_condition_map, trimmed) do
      {:ok, val} ->
        {:ok, val}

      :error ->
        case parse_existential_life_condition(trimmed) do
          {:ok, cond_expr} -> {:ok, cond_expr}
          _ -> {:error, {:invalid_unless_condition, raw}}
        end
    end
  end

  def parse_value(:sac_permanent_filter, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@sac_permanent_filter_map, raw |> String.trim() |> String.downcase()) do
      {:ok, pred} -> {:ok, pred}
      :error -> {:error, {:invalid_sac_permanent_filter, raw}}
    end
  end

  def parse_value(:dynamic_pt_mod, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@dynamic_pt_mod_map, String.trim(raw)) do
      {:ok, mod} -> {:ok, mod}
      :error -> {:error, {:invalid_dynamic_pt_mod, raw}}
    end
  end

  def parse_value(:damageable_creature_subject, raw, slot_ctx) when is_binary(raw) do
    match_subject_slot(:damageable_creature_subject, raw, slot_ctx)
  end

  def parse_value(:cast_spell_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_cast_spell_filter(String.trim(raw), raw)
  end

  def parse_value(:energy_amount, raw, _slot_ctx) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      Regex.match?(~r/\A(?:\{E\})+\z/, trimmed) ->
        {:ok, div(byte_size(trimmed), 3)}

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) \{E\}\z/, trimmed) ->
        [_, n_raw] = match
        parse_value(:pos_number, n_raw, %{})

      true ->
        {:error, {:invalid_energy_amount, raw}}
    end
  end

  def parse_value(:gy_encore_filter, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@gy_encore_filter_map, String.trim(raw)) do
      {:ok, pred} -> {:ok, pred}
      :error -> {:error, {:invalid_gy_encore_filter, raw}}
    end
  end

  def parse_value(:signed_x_pt_mod, raw, _slot_ctx) when is_binary(raw) do
    case Map.fetch(@signed_x_pt_mod_map, String.trim(raw)) do
      {:ok, mod} -> {:ok, mod}
      :error -> {:error, {:invalid_signed_x_pt_mod, raw}}
    end
  end

  def parse_value(:opponent_hand_condition, raw, _slot_ctx) when is_binary(raw) do
    parse_opponent_hand_condition(String.trim(raw), raw)
  end

  def parse_value(:prevention_damage_recipient, raw, _slot_ctx) when is_binary(raw) do
    parse_prevention_damage_recipient(String.trim(raw), raw)
  end

  def parse_value(:sentence_if_condition, raw, _slot_ctx) when is_binary(raw) do
    parse_sentence_if_condition(String.trim(raw), raw)
  end

  def parse_value(:sacrifice_trigger_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_sacrifice_trigger_filter(String.trim(raw), raw)
  end

  def parse_value(:sacrifice_plural_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_sacrifice_plural_filter(String.trim(raw), raw)
  end

  def parse_value(:legendary_trigger_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_legendary_trigger_filter(String.trim(raw), raw)
  end

  def parse_value(:copy_permanent_filter, raw, _slot_ctx) when is_binary(raw) do
    parse_copy_permanent_filter(String.trim(raw), raw)
  end

  # Inline the ordered type list so ClauseRecorder sees the same guards.
  def parse_value(type, raw, _slot_ctx)
      when type in unquote(@closed_types) and is_binary(raw) do
    key = if type == :damage_kind, do: raw, else: String.trim(raw)

    case Map.fetch(Map.fetch!(@closed_tables, type), key) do
      {:ok, val} -> {:ok, val}
      :error -> {:error, {:invalid_slot_value, type, raw}}
    end
  end

  def parse_value(type, raw, _subjects), do: {:error, {:unknown_slot_type, type, raw}}

  # --- Helpers for `parse_value/3` ---

  defp parse_canonical_mana_cost(raw, canonical_re) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" ->
        {:error, {:empty_mana_cost, raw}}

      not Regex.match?(canonical_re, trimmed) ->
        {:error, {:non_canonical_mana_cost, raw}}

      true ->
        parse_nonzero_mana_cost(trimmed, raw)
    end
  end

  defp parse_nonzero_mana_cost(trimmed, raw) do
    with {:ok, cost} <- ManaCost.parse(trimmed) do
      if ManaCost.zero?(cost), do: {:error, {:zero_mana_cost, raw}}, else: {:ok, cost}
    end
  end

  defp parse_cost_element_list(raw, parser_fn, invalid_tag) do
    parts = String.split(raw, ", ", trim: false)

    if parts == [] or Enum.any?(parts, &(String.trim(&1) == "")) do
      {:error, {invalid_tag, raw}}
    else
      with {:ok, costs} <- parse_each_cost_element(parts, parser_fn),
           :ok <- Preme.CostLimits.check(costs, :text) do
        {:ok, costs}
      end
    end
  end

  defp parse_each_cost_element(parts, parser_fn) do
    Enum.reduce_while(parts, {:ok, []}, fn seg, {:ok, acc} ->
      case parser_fn.(seg) do
        {:ok, elems} when is_list(elems) -> {:cont, {:ok, acc ++ elems}}
        {:ok, elem} -> {:cont, {:ok, acc ++ [elem]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp parse_unique_keywords(items, kw_lookup, raw) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case lookup_unique_keyword(item, acc, kw_lookup, raw) do
        {:ok, kws} when is_list(kws) -> {:cont, {:ok, acc ++ kws}}
        {:ok, atom} -> {:cont, {:ok, acc ++ [atom]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp lookup_unique_keyword(item, acc, kw_lookup, raw) do
    trimmed = String.trim(item)
    norm = String.downcase(trimmed)

    case Map.fetch(kw_lookup, norm) do
      {:ok, atom} ->
        check_unique_keyword_atom(atom, acc, raw)

      :error ->
        case Regex.run(~r/\Atoxic ([1-9][0-9]*)\z/i, trimmed) do
          [_, n_str] ->
            check_unique_keyword_atom({:toxic, String.to_integer(n_str)}, acc, raw)

          _ ->
            lookup_unique_protection_keyword(trimmed, acc, raw)
        end
    end
  end

  defp check_unique_keyword_atom(atom, acc, raw) do
    if atom in acc, do: {:error, {:duplicate_keyword_in_list, raw}}, else: {:ok, atom}
  end

  defp lookup_unique_protection_keyword(trimmed, acc, raw) do
    with [_, qual_raw] <- Regex.run(~r/\Aprotection from (.+)\z/i, trimmed),
         {:ok, preds} <- parse_value(:protection_quality_list, qual_raw, %{}) do
      prot_kws = Enum.map(preds, &{:protection, &1})

      if Enum.any?(prot_kws, &(&1 in acc)) do
        {:error, {:duplicate_keyword_in_list, raw}}
      else
        {:ok, prot_kws}
      end
    else
      _ -> {:error, {:invalid_keyword_list, raw}}
    end
  end

  # Splits comma/"and" English keyword lists while leaving internal "from ..." clauses
  # and "instant and sorcery spells" inside "protection from ..." intact.
  defp split_keyword_english_list(""), do: :error

  defp split_keyword_english_list(trimmed) do
    cond do
      match = Regex.run(~r/\A(.+?), and (?!from )(.+)\z/iu, trimmed) ->
        split_keyword_oxford_list(match)

      match = Regex.run(~r/\A(.+?)(?<!\binstant) and (?!from )(.+)\z/iu, trimmed) ->
        split_keyword_pair_list(match)

      Regex.match?(~r/, (?!from |and from )/i, trimmed) ->
        :error

      true ->
        {:ok, [trimmed]}
    end
  end

  defp split_keyword_oxford_list([_, head, tail]) do
    parts = Regex.split(~r/, (?!from |and from )/i, head, trim: false)
    all = parts ++ [tail]
    if length(parts) >= 2 and all_nonempty?(all), do: {:ok, all}, else: :error
  end

  defp split_keyword_pair_list([_, a, b]) do
    if not Regex.match?(~r/, (?!from |and from )/i, a) and
         not Regex.match?(~r/, (?!from |and from )/i, b) and
         all_nonempty?([a, b]) do
      {:ok, [a, b]}
    else
      :error
    end
  end

  defp parse_combat_creature_filter(trimmed, raw) do
    cond do
      trimmed == "a creature" ->
        {:ok, {:and, [:permanent, {:type, :creature}]}}

      trimmed == "a creature with flying" ->
        {:ok, {:and, [:permanent, {:type, :creature}, {:keyword, :flying}]}}

      match = Regex.run(~r/\Aa non-([A-Z][A-Za-z'’-]*) creature\z/u, trimmed) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok, {:and, [:permanent, {:type, :creature}, {:not, {:subtype, st}}]}}
        else
          {:error, {:invalid_combat_creature_filter, raw}}
        end

      match = Regex.run(~r/\Aa non(white|blue|black|red|green) creature\z/, trimmed) ->
        [_, c] = match

        {:ok,
         {:and,
          [:permanent, {:type, :creature}, {:not, {:color, Map.fetch!(@card_color_map, c)}}]}}

      match =
          Regex.run(
            ~r/\Aa (white|blue|black|red|green) or (white|blue|black|red|green) creature\z/,
            trimmed
          ) ->
        [_, c1, c2] = match

        if c1 != c2 do
          {:ok,
           {:and,
            [
              :permanent,
              {:type, :creature},
              {:or,
               [
                 {:color, Map.fetch!(@card_color_map, c1)},
                 {:color, Map.fetch!(@card_color_map, c2)}
               ]}
            ]}}
        else
          {:error, {:invalid_combat_creature_filter, raw}}
        end

      true ->
        {:error, {:invalid_combat_creature_filter, raw}}
    end
  end

  defp parse_delayed_dies_filter(trimmed, raw) do
    case String.downcase(trimmed) do
      "a creature" ->
        {:ok, {:and, [:permanent, {:type, :creature}]}}

      "a nontoken creature" ->
        {:ok, {:and, [:permanent, :nontoken, {:type, :creature}]}}

      "a creature you control" ->
        {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}

      "a nontoken creature you control" ->
        {:ok, {:and, [:permanent, :nontoken, {:type, :creature}, {:controller, :you}]}}

      _ ->
        {:error, {:invalid_delayed_dies_filter, raw}}
    end
  end

  defp parse_choose_own_permanent(trimmed, raw) do
    down = String.downcase(trimmed)

    case Regex.run(
           ~r/\A(a|an|another)\s+(?:(.+?)\s+)?(land|creature|permanent|artifact|enchantment)\z/,
           down
         ) do
      [_, det, mod_str, noun] ->
        other_parts = if det == "another", do: [:other], else: []
        noun_parts = choose_perm_noun_parts(noun)

        case parse_choose_own_permanent_mod(mod_str) do
          {:ok, mod_parts} ->
            {:ok, combine_pred_parts([:permanent] ++ other_parts ++ mod_parts ++ noun_parts)}

          :error ->
            {:error, {:invalid_choose_own_permanent, raw}}
        end

      _ ->
        {:error, {:invalid_choose_own_permanent, raw}}
    end
  end

  defp choose_perm_noun_parts("permanent"), do: []
  defp choose_perm_noun_parts("land"), do: [{:type, :land}]
  defp choose_perm_noun_parts("creature"), do: [{:type, :creature}]
  defp choose_perm_noun_parts("artifact"), do: [{:type, :artifact}]
  defp choose_perm_noun_parts("enchantment"), do: [{:type, :enchantment}]

  defp parse_choose_own_permanent_mod(""), do: {:ok, []}
  defp parse_choose_own_permanent_mod("nonland"), do: {:ok, [{:not, {:type, :land}}]}
  defp parse_choose_own_permanent_mod("basic"), do: {:ok, [{:supertype, :basic}]}
  defp parse_choose_own_permanent_mod("nonbasic"), do: {:ok, [{:not, {:supertype, :basic}}]}
  defp parse_choose_own_permanent_mod("legendary"), do: {:ok, [{:supertype, :legendary}]}
  defp parse_choose_own_permanent_mod("tapped"), do: {:ok, [:tapped]}
  defp parse_choose_own_permanent_mod("untapped"), do: {:ok, [{:not, :tapped}]}

  defp parse_choose_own_permanent_mod(mod_str) do
    cond do
      Map.has_key?(@card_color_map, mod_str) ->
        {:ok, [{:color, Map.fetch!(@card_color_map, mod_str)}]}

      match =
          Regex.run(~r/\A(white|blue|black|red|green) or (white|blue|black|red|green)\z/, mod_str) ->
        [_, c1, c2] = match

        if c1 != c2 do
          {:ok,
           [
             {:or,
              [
                {:color, Map.fetch!(@card_color_map, c1)},
                {:color, Map.fetch!(@card_color_map, c2)}
              ]}
           ]}
        else
          :error
        end

      match = Regex.run(~r/\Anon(white|blue|black|red|green)\z/, mod_str) ->
        [_, c] = match
        {:ok, [{:not, {:color, Map.fetch!(@card_color_map, c)}}]}

      true ->
        :error
    end
  end

  defp parse_choose_hand_card(trimmed, raw) do
    cond do
      match =
          Regex.run(
            ~r/\A(?:a|an)\s+(Time Lord|[A-Z][A-Za-z'’-]*)\s+permanent card\z/u,
            trimmed
          ) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok, {:and, [:permanent_card, {:subtype, st}]}}
        else
          {:error, {:invalid_choose_hand_card, raw}}
        end

      match =
          Regex.run(
            ~r/\A(?:a|an)\s+(?:(.+?)\s+)?(land|creature|artifact|enchantment|planeswalker|permanent) card\z/i,
            trimmed
          ) ->
        [_, mod_str, noun] = match
        mod_down = String.downcase(mod_str)
        noun_down = String.downcase(noun)
        noun_parts = choose_hand_noun_parts(noun_down)

        case parse_choose_hand_mod(mod_down, true) do
          {:ok, mod_parts} -> {:ok, combine_pred_parts(noun_parts ++ mod_parts)}
          :error -> {:error, {:invalid_choose_hand_card, raw}}
        end

      true ->
        {:error, {:invalid_choose_hand_card, raw}}
    end
  end

  defp parse_choose_hand_cards_plural(trimmed, raw) do
    case Regex.run(
           ~r/\A(?:(.+?)\s+)?(land|creature|artifact|enchantment|planeswalker|permanent) cards\z/i,
           trimmed
         ) do
      [_, mod_str, noun] ->
        mod_down = String.downcase(mod_str)
        noun_down = String.downcase(noun)
        noun_parts = choose_hand_noun_parts(noun_down)

        case parse_choose_hand_mod(mod_down, false) do
          {:ok, mod_parts} -> {:ok, combine_pred_parts(noun_parts ++ mod_parts)}
          :error -> {:error, {:invalid_choose_hand_cards_plural, raw}}
        end

      _ ->
        {:error, {:invalid_choose_hand_cards_plural, raw}}
    end
  end

  defp choose_hand_noun_parts("permanent"), do: [:permanent_card]
  defp choose_hand_noun_parts("land"), do: [:card, {:type, :land}]
  defp choose_hand_noun_parts("creature"), do: [:card, {:type, :creature}]
  defp choose_hand_noun_parts("artifact"), do: [:card, {:type, :artifact}]
  defp choose_hand_noun_parts("enchantment"), do: [:card, {:type, :enchantment}]
  defp choose_hand_noun_parts("planeswalker"), do: [:card, {:type, :planeswalker}]

  defp parse_choose_hand_mod("", _allow_or?), do: {:ok, []}
  defp parse_choose_hand_mod("basic", _allow_or?), do: {:ok, [{:supertype, :basic}]}
  defp parse_choose_hand_mod("legendary", _allow_or?), do: {:ok, [{:supertype, :legendary}]}
  defp parse_choose_hand_mod("artifact", _allow_or?), do: {:ok, [{:type, :artifact}]}

  defp parse_choose_hand_mod(mod_str, allow_or?) do
    cond do
      Map.has_key?(@card_color_map, mod_str) ->
        {:ok, [{:color, Map.fetch!(@card_color_map, mod_str)}]}

      String.starts_with?(mod_str, "non") and
          Map.has_key?(@card_color_map, String.trim_leading(mod_str, "non")) ->
        c = Map.fetch!(@card_color_map, String.trim_leading(mod_str, "non"))
        {:ok, [{:not, {:color, c}}]}

      allow_or? ->
        parse_choose_hand_or_color(mod_str)

      true ->
        :error
    end
  end

  defp parse_choose_hand_or_color(mod_str) do
    case String.split(mod_str, " or ") do
      [c1, c2] ->
        with {:ok, a1} <- Map.fetch(@card_color_map, c1),
             {:ok, a2} <- Map.fetch(@card_color_map, c2) do
          {:ok, [{:or, [{:color, a1}, {:color, a2}]}]}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp combine_pred_parts([single]), do: single
  defp combine_pred_parts(parts), do: {:and, parts}

  defp parse_additional_cost_phrase("sacrifice a creature", _raw),
    do:
      {:ok, %{id: :sacrifice, cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, 1}]}}

  defp parse_additional_cost_phrase("discard a card", _raw),
    do: {:ok, %{id: :discard, cost: [{:discard, :any, 1}]}}

  defp parse_additional_cost_phrase("discard a card at random", _raw),
    do: {:ok, %{id: :discard_random, cost: [{:discard_random, :card, 1}]}}

  defp parse_additional_cost_phrase("discard a land card", _raw),
    do: {:ok, %{id: :discard, cost: [{:discard, {:and, [:card, {:type, :land}]}, 1}]}}

  defp parse_additional_cost_phrase("exile a creature you control", _raw),
    do:
      {:ok,
       %{id: :exile, cost: [{:exile_permanent, {:and, [:permanent, {:type, :creature}]}, 1}]}}

  defp parse_additional_cost_phrase("exile a creature card from your graveyard", _raw),
    do:
      {:ok,
       %{id: :exile, cost: [{:exile_from_graveyard, {:and, [:card, {:type, :creature}]}, 1}]}}

  defp parse_additional_cost_phrase("exile a card from your graveyard", _raw),
    do: {:ok, %{id: :exile, cost: [{:exile_from_graveyard, :card, 1}]}}

  defp parse_additional_cost_phrase(trimmed, raw) do
    parsers = [
      &parse_add_cost_pay_mana/2,
      &parse_add_cost_pay_life/2,
      &parse_add_cost_sacrifice/2,
      &parse_add_cost_return/2,
      &parse_add_cost_exile_gy/2,
      &parse_add_cost_discard_plural/2,
      &parse_add_cost_put_counter/2,
      &parse_add_cost_reveal_hand/2
    ]

    Enum.find_value(parsers, {:error, {:invalid_additional_cost, raw}}, & &1.(trimmed, raw))
  end

  defp parse_add_cost_pay_mana(trimmed, _raw) do
    with [_, cost_str] <- Regex.run(~r/^pay ((?:\{[0-9WUBRGCS\/]+\})+)$/, trimmed),
         {:ok, mc} <- parse_value(:mana_cost, cost_str, %{}) do
      {:ok, %{id: :pay, cost: [{:mana, mc}]}}
    else
      _ -> nil
    end
  end

  defp parse_add_cost_pay_life(trimmed, _raw) do
    case Regex.run(~r/^pay ([1-9][0-9]*) life$/, trimmed) do
      [_, n_str] -> {:ok, %{id: :pay_life, cost: [{:pay_life, String.to_integer(n_str)}]}}
      _ -> nil
    end
  end

  defp parse_add_cost_sacrifice(trimmed, _raw) do
    cond do
      match = Regex.run(~r/^sacrifice ([a-z]+|[1-9][0-9]*) creatures$/, trimmed) ->
        [_, n_raw] = match

        case parse_value(:plural_number, n_raw, %{}) do
          {:ok, n} ->
            {:ok,
             %{id: :sacrifice, cost: [{:sacrifice, {:and, [:permanent, {:type, :creature}]}, n}]}}

          _ ->
            nil
        end

      match = Regex.run(~r/^sacrifice (?:a|an) (.+)$/, trimmed) ->
        [_, target_str] = match

        case parse_add_cost_sac_filter(target_str) do
          {:ok, pred} -> {:ok, %{id: :sacrifice, cost: [{:sacrifice, pred, 1}]}}
          :error -> nil
        end

      true ->
        nil
    end
  end

  defp parse_add_cost_sac_filter("artifact or creature"),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}]}}

  defp parse_add_cost_sac_filter("creature or artifact"),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :creature}, {:type, :artifact}]}]}}

  defp parse_add_cost_sac_filter("creature or enchantment"),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :creature}, {:type, :enchantment}]}]}}

  defp parse_add_cost_sac_filter("creature or land"),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :creature}, {:type, :land}]}]}}

  defp parse_add_cost_sac_filter("creature or planeswalker"),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :creature}, {:type, :planeswalker}]}]}}

  defp parse_add_cost_sac_filter("artifact"), do: {:ok, {:and, [:permanent, {:type, :artifact}]}}
  defp parse_add_cost_sac_filter("land"), do: {:ok, {:and, [:permanent, {:type, :land}]}}

  defp parse_add_cost_sac_filter("enchantment"),
    do: {:ok, {:and, [:permanent, {:type, :enchantment}]}}

  defp parse_add_cost_sac_filter("permanent"), do: {:ok, :permanent}
  defp parse_add_cost_sac_filter("nonland permanent"), do: {:ok, :nonland_permanent}

  defp parse_add_cost_sac_filter(str) do
    cond do
      match = Regex.run(~r/^(white|blue|black|red|green) permanent$/, str) ->
        [_, c_str] = match

        case parse_value(:color, c_str, %{}) do
          {:ok, color} -> {:ok, {:and, [:permanent, {:color, color}]}}
          _ -> :error
        end

      CreatureTypes.member?(str) ->
        {:ok, {:and, [:permanent, {:subtype, str}]}}

      true ->
        :error
    end
  end

  defp parse_add_cost_return(trimmed, _raw) do
    case Regex.run(
           ~r/^return (?:a|an) (permanent|land|creature) you control to its owner's hand$/,
           trimmed
         ) do
      [_, "permanent"] ->
        {:ok, %{id: :return, cost: [{:return_to_hand, :permanent, 1}]}}

      [_, "land"] ->
        {:ok, %{id: :return, cost: [{:return_to_hand, {:and, [:permanent, {:type, :land}]}, 1}]}}

      [_, "creature"] ->
        {:ok,
         %{id: :return, cost: [{:return_to_hand, {:and, [:permanent, {:type, :creature}]}, 1}]}}

      _ ->
        nil
    end
  end

  defp parse_add_cost_exile_gy(trimmed, _raw) do
    with [_, n_raw, maybe_creature] <-
           Regex.run(
             ~r/^exile ([a-z]+|[1-9][0-9]*) (creature )?cards from your graveyard$/,
             trimmed
           ),
         {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
      pred =
        if maybe_creature == "creature ",
          do: {:and, [:card, {:type, :creature}]},
          else: :card

      {:ok, %{id: :exile, cost: [{:exile_from_graveyard, pred, n}]}}
    else
      _ -> nil
    end
  end

  defp parse_add_cost_discard_plural(trimmed, _raw) do
    with [_, n_raw] <- Regex.run(~r/^discard ([a-z]+|[1-9][0-9]*) cards$/, trimmed),
         {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
      {:ok, %{id: :discard, cost: [{:discard, :any, n}]}}
    else
      _ -> nil
    end
  end

  defp parse_add_cost_put_counter(trimmed, _raw) do
    with [_, k_raw] <-
           Regex.run(~r/^put (?:a|an) (.+?) counter on a creature you control$/, trimmed),
         {:ok, k} <- parse_value(:counter_kind, k_raw, %{}) do
      {:ok,
       %{
         id: :put_counter,
         cost: [{:add_counters_other, {:and, [:permanent, {:type, :creature}]}, k, 1}]
       }}
    else
      _ -> nil
    end
  end

  defp parse_add_cost_reveal_hand(trimmed, _raw) do
    with [_, st] <-
           Regex.run(
             ~r/^reveal (?:a|an) (Time Lord|[A-Z][A-Za-z'’-]*) card from your hand$/u,
             trimmed
           ),
         true <- CreatureTypes.member?(st) do
      {:ok, %{id: :reveal, cost: [{:reveal_from_hand, {:and, [:card, {:subtype, st}]}, 1}]}}
    else
      _ -> nil
    end
  end

  defp parse_spell_cost_filter("Spells", _raw),
    do: {:ok, :any}

  defp parse_spell_cost_filter("Instant spells", _raw),
    do: {:ok, {:type, :instant}}

  defp parse_spell_cost_filter("Sorcery spells", _raw),
    do: {:ok, {:type, :sorcery}}

  defp parse_spell_cost_filter("White spells", _raw),
    do: {:ok, {:color, :white}}

  defp parse_spell_cost_filter("Blue spells", _raw),
    do: {:ok, {:color, :blue}}

  defp parse_spell_cost_filter("Black spells", _raw),
    do: {:ok, {:color, :black}}

  defp parse_spell_cost_filter("Red spells", _raw),
    do: {:ok, {:color, :red}}

  defp parse_spell_cost_filter("Green spells", _raw),
    do: {:ok, {:color, :green}}

  defp parse_spell_cost_filter("Artifact and enchantment spells", _raw),
    do: {:ok, {:or, [{:type, :artifact}, {:type, :enchantment}]}}

  defp parse_spell_cost_filter("Artifact, instant, and sorcery spells", _raw),
    do: {:ok, {:or, [{:type, :artifact}, {:type, :instant}, {:type, :sorcery}]}}

  defp parse_spell_cost_filter("Instant and sorcery spells", _raw),
    do: {:ok, {:or, [{:type, :instant}, {:type, :sorcery}]}}

  defp parse_spell_cost_filter("Enchantment spells", _raw),
    do: {:ok, {:type, :enchantment}}

  defp parse_spell_cost_filter("Artifact spells", _raw),
    do: {:ok, {:type, :artifact}}

  defp parse_spell_cost_filter("Creature spells", _raw),
    do: {:ok, {:type, :creature}}

  defp parse_spell_cost_filter("Noncreature spells", _raw),
    do: {:ok, {:not, {:type, :creature}}}

  defp parse_spell_cost_filter("Nonartifact spells", _raw),
    do: {:ok, {:not, {:type, :artifact}}}

  defp parse_spell_cost_filter("Legendary creature spells", _raw),
    do: {:ok, {:and, [{:supertype, :legendary}, {:type, :creature}]}}

  defp parse_spell_cost_filter("Multicolored spells", _raw),
    do: {:ok, @multicolored_pred}

  defp parse_spell_cost_filter(trimmed, raw) do
    cond do
      match =
          Regex.run(
            ~r/^(Time Lord|[A-Z][A-Za-z'’-]*) spells and (Time Lord|[A-Z][A-Za-z'’-]*) spells$/u,
            trimmed
          ) ->
        parse_two_subtype_spell_filter(match, raw)

      match = Regex.run(~r/^(Time Lord|[A-Z][A-Za-z'’-]*) spells$/u, trimmed) ->
        [_, st] = match

        if CreatureTypes.member?(st),
          do: {:ok, {:subtype, st}},
          else: {:error, {:invalid_spell_cost_filter, raw}}

      true ->
        {:error, {:invalid_spell_cost_filter, raw}}
    end
  end

  defp parse_two_subtype_spell_filter([_, a, b], raw) do
    if a != b and CreatureTypes.member?(a) and CreatureTypes.member?(b) do
      {:ok, {:or, [{:subtype, a}, {:subtype, b}]}}
    else
      {:error, {:invalid_spell_cost_filter, raw}}
    end
  end

  defp parse_look_reveal_card_filter("an artifact", _raw), do: {:ok, {:type, :artifact}}
  defp parse_look_reveal_card_filter("a creature", _raw), do: {:ok, {:type, :creature}}

  defp parse_look_reveal_card_filter("a creature or land", _raw),
    do: {:ok, {:or, [{:type, :creature}, {:type, :land}]}}

  defp parse_look_reveal_card_filter("an instant or sorcery", _raw),
    do: {:ok, {:or, [{:type, :instant}, {:type, :sorcery}]}}

  defp parse_look_reveal_card_filter("a permanent", _raw), do: {:ok, :permanent_card}
  defp parse_look_reveal_card_filter("a colorless", _raw), do: {:ok, {:not, @colored_pred}}

  defp parse_look_reveal_card_filter(trimmed, raw) do
    case Regex.run(~r/\A(?:a|an) (Time Lord|[A-Z][A-Za-z'’-]*) or land\z/u, trimmed) do
      [_, st] ->
        if CreatureTypes.member?(st),
          do: {:ok, {:or, [{:subtype, st}, {:type, :land}]}},
          else: {:error, {:invalid_look_reveal_card_filter, raw}}

      _ ->
        {:error, {:invalid_look_reveal_card_filter, raw}}
    end
  end

  defp parse_blocker_attacker_filter("creatures with flying", _raw),
    do: {:ok, {:and, [{:type, :creature}, {:keyword, :flying}]}}

  defp parse_blocker_attacker_filter("creatures you control", _raw),
    do: {:ok, {:and, [{:type, :creature}, {:controller, :you}]}}

  defp parse_blocker_attacker_filter("artifact creatures", _raw),
    do: {:ok, {:and, [{:type, :artifact}, {:type, :creature}]}}

  defp parse_blocker_attacker_filter(trimmed, raw) do
    cond do
      match = Regex.run(~r/\Acreatures with power ([1-9][0-9]*) or (greater|less)\z/, trimmed) ->
        [_, n_str, dir] = match
        cmp = if dir == "greater", do: :gte, else: :lte
        {:ok, {:and, [{:type, :creature}, {:stat_cmp, :power, cmp, String.to_integer(n_str)}]}}

      match =
          Regex.run(
            ~r/\A(white|blue|black|red|green) creatures with power ([1-9][0-9]*) or greater\z/,
            trimmed
          ) ->
        [_, c_str, n_str] = match

        {:ok,
         {:and,
          [
            {:type, :creature},
            {:color, Map.fetch!(@card_color_map, c_str)},
            {:stat_cmp, :power, :gte, String.to_integer(n_str)}
          ]}}

      match = Regex.run(~r/\A(white|blue|black|red|green) creatures\z/, trimmed) ->
        [_, c_str] = match
        {:ok, {:and, [{:type, :creature}, {:color, Map.fetch!(@card_color_map, c_str)}]}}

      true ->
        parse_blocker_attacker_subtype(trimmed, raw)
    end
  end

  defp parse_blocker_attacker_subtype(trimmed, raw) do
    with {:ok, singular} <- Subtypes.singularize_permanent_subtype(trimmed),
         true <- CreatureTypes.member?(singular) do
      {:ok, {:subtype, singular}}
    else
      _ -> {:error, {:invalid_blocker_attacker_filter, raw}}
    end
  end

  defp split_protection_quality_list(""), do: :error

  defp split_protection_quality_list(trimmed) do
    cond do
      match = Regex.run(~r/\A(.+?), and from (.+)\z/iu, trimmed) ->
        split_prot_oxford_list(match)

      match = Regex.run(~r/\A(.+?) and from (.+)\z/iu, trimmed) ->
        split_prot_pair_list(match)

      Regex.match?(~r/, from /i, trimmed) ->
        :error

      true ->
        {:ok, [trimmed]}
    end
  end

  defp split_prot_oxford_list([_, head, tail]) do
    parts = Regex.split(~r/, from /i, head, trim: false)
    all = parts ++ [tail]

    if length(parts) >= 2 and not Regex.match?(~r/(?:, from | and from )/i, tail) and
         all_nonempty?(all) do
      {:ok, all}
    else
      :error
    end
  end

  defp split_prot_pair_list([_, a, b]) do
    if not Regex.match?(~r/(?:, from | and from )/i, a) and
         not Regex.match?(~r/(?:, from | and from )/i, b) and
         all_nonempty?([a, b]) do
      {:ok, [a, b]}
    else
      :error
    end
  end

  defp all_nonempty?(items), do: Enum.all?(items, &(String.trim(&1) != ""))

  defp parse_protection_quality_items(items, raw) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      append_protection_quality_item(String.trim(item), acc, raw)
    end)
  end

  defp append_protection_quality_item(item, acc, raw) do
    case parse_single_protection_quality(item, raw) do
      {:ok, preds} ->
        if Enum.any?(preds, &(&1 in acc)) do
          {:halt, {:error, {:duplicate_protection_quality, raw}}}
        else
          {:cont, {:ok, acc ++ preds}}
        end

      {:error, _} = err ->
        {:halt, err}
    end
  end

  defp parse_single_protection_quality(item, raw) do
    norm = String.downcase(item)

    cond do
      norm == "everything" ->
        {:error, {:protection_everything_excluded, raw}}

      Map.has_key?(@protection_quality_map, norm) ->
        {:ok, Map.fetch!(@protection_quality_map, norm)}

      true ->
        parse_protection_subtype_quality(item, raw)
    end
  end

  defp parse_protection_subtype_quality(item, raw) do
    case Subtypes.singularize_permanent_subtype(item) do
      {:ok, singular} ->
        {:ok, [{:subtype, singular}]}

      :error ->
        if Subtypes.spell_subtype?(item),
          do: {:ok, [{:subtype, item}]},
          else: {:error, {:invalid_protection_quality, raw}}
    end
  end

  defp parse_permanent_trigger_filter("{SELF} or another creature you control", _raw, _slot_ctx) do
    {:ok,
     {:predicate,
      {:or, [:self, {:and, [:other, :permanent, {:type, :creature}, {:controller, :you}]}]}}}
  end

  defp parse_permanent_trigger_filter("a creature an opponent controls", _raw, _slot_ctx) do
    {:ok, {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}}
  end

  defp parse_permanent_trigger_filter("another nontoken creature", _raw, _slot_ctx) do
    {:ok, {:predicate, {:and, [:other, :permanent, :nontoken, {:type, :creature}]}}}
  end

  defp parse_permanent_trigger_filter(trimmed, raw, slot_ctx) do
    parsers = [
      &parse_ptf_self_or_subtype/3,
      &parse_ptf_nontoken_subtype/3,
      &parse_ptf_colored_creature/3,
      &parse_ptf_power_creature/3,
      &parse_ptf_keyword_creature/3,
      &parse_ptf_general_permanent/3,
      &parse_ptf_subtype/3
    ]

    Enum.find_value(parsers, {:error, {:invalid_permanent_trigger_filter, raw}}, fn parser ->
      parser.(trimmed, raw, slot_ctx)
    end)
  end

  defp parse_ptf_self_or_subtype(trimmed, raw, _slot_ctx) do
    with [_, nontok, sub] <-
           Regex.run(
             ~r/^\{SELF\} or another (?:(nontoken) )?(Time Lord|[A-Z][A-Za-z'’-]*) you control$/u,
             trimmed
           ) do
      if Subtypes.permanent_subtype?(sub) do
        parts =
          [:other, :permanent] ++
            nontoken_prefix(nontok) ++
            [{:subtype, sub}, {:controller, :you}]

        {:ok, {:predicate, {:or, [:self, {:and, parts}]}}}
      else
        {:error, {:invalid_permanent_subtype, sub, raw}}
      end
    end
  end

  defp nontoken_prefix("nontoken"), do: [:nontoken]
  defp nontoken_prefix(_), do: []

  defp parse_ptf_nontoken_subtype(trimmed, raw, _slot_ctx) do
    with [_, det, sub] <-
           Regex.run(
             ~r/^(another|an|a) nontoken (Time Lord|[A-Z][A-Za-z'’-]*) you control$/u,
             trimmed
           ) do
      if Subtypes.permanent_subtype?(sub) do
        parts =
          det_other_prefix(det) ++ [:permanent, :nontoken, {:subtype, sub}, {:controller, :you}]

        {:ok, {:predicate, {:and, parts}}}
      else
        {:error, {:invalid_permanent_subtype, sub, raw}}
      end
    end
  end

  defp parse_ptf_colored_creature(trimmed, _raw, _slot_ctx) do
    with [_, color_str] <-
           Regex.run(~r/^a (white|blue|black|red|green) creature you control$/, trimmed) do
      color = Map.fetch!(@card_color_map, color_str)

      {:ok,
       {:predicate,
        {:and, [:permanent, {:type, :creature}, {:color, color}, {:controller, :you}]}}}
    end
  end

  defp parse_ptf_power_creature(trimmed, _raw, _slot_ctx) do
    with [_, det, n_str, dir] <-
           Regex.run(
             ~r/^(another|a) creature you control with power (0|[1-9][0-9]*) or (greater|less)$/,
             trimmed
           ) do
      n = String.to_integer(n_str)
      cmp = if dir == "greater", do: :gte, else: :lte

      parts =
        det_other_prefix(det) ++
          [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, cmp, n}]

      {:ok, {:predicate, {:and, parts}}}
    end
  end

  defp parse_ptf_keyword_creature(trimmed, raw, slot_ctx) do
    with [_, det, kw_str] <-
           Regex.run(~r/^(another|a) creature you control with ([A-Za-z ]+)$/, trimmed) do
      kw_lookup = keyword_lookup_map(slot_ctx)

      case Map.fetch(kw_lookup, String.downcase(String.trim(kw_str))) do
        {:ok, kw} ->
          parts =
            det_other_prefix(det) ++
              [:permanent, {:type, :creature}, {:controller, :you}, {:keyword, kw}]

          {:ok, {:predicate, {:and, parts}}}

        :error ->
          {:error, {:invalid_permanent_trigger_filter, raw}}
      end
    end
  end

  defp parse_ptf_general_permanent(trimmed, raw, _slot_ctx) do
    with [_, det, nontok, non_sub, noun] <-
           Regex.run(
             ~r/^(another|an|a) (?:(nontoken)(?:, (?=non-)| ))?(?:non-(Time Lord|[A-Z][A-Za-z'’-]*) )?(artifact|creature|enchantment|land|planeswalker|permanent) you control$/u,
             trimmed
           ) do
      # CR 205.3m: "non-[type]" must name an existing creature type.
      if non_sub == "" or CreatureTypes.member?(non_sub),
        do: {:ok, {:predicate, permanent_trigger_pred(det, nontok, non_sub, noun)}},
        else: {:error, {:invalid_subtype, non_sub, raw}}
    end
  end

  defp parse_ptf_subtype(trimmed, raw, _slot_ctx) do
    with [_, det, sub] <-
           Regex.run(~r/^(another|an|a) (Time Lord|[A-Z][A-Za-z'’-]*) you control$/u, trimmed) do
      # CR 205.3g–m: Must be a closed permanent subtype (excludes planeswalker fallback & spell types).
      if Subtypes.permanent_subtype?(sub) do
        parts = det_other_prefix(det) ++ [:permanent, {:subtype, sub}, {:controller, :you}]
        {:ok, {:predicate, {:and, parts}}}
      else
        {:error, {:invalid_permanent_subtype, sub, raw}}
      end
    end
  end

  defp det_other_prefix("another"), do: [:other]
  defp det_other_prefix(_det), do: []

  defp parse_if_condition("if you attacked this turn", _raw),
    do: {:ok, {:attacked_this_turn, :controller}}

  defp parse_if_condition(
         "if a permanent left the battlefield under your control this turn",
         _raw
       ),
       do: {:ok, :permanent_left_under_your_control}

  defp parse_if_condition("if a creature died this turn", _raw),
    do: {:ok, :creature_died_this_turn}

  defp parse_if_condition("if an opponent lost life this turn", _raw),
    do: {:ok, {:lost_life_this_turn, :each_opponent}}

  defp parse_if_condition("if it was kicked", _raw),
    do: {:ok, {:paid_cost?, :kicker}}

  defp parse_if_condition("if it targets a tapped creature", _raw),
    do: {:ok, {:targets_match, {:and, [:permanent, {:type, :creature}, :tapped]}}}

  defp parse_if_condition(trimmed, raw) do
    parsers = [
      &parse_if_control_count/1,
      &parse_if_gained_life/1,
      &parse_if_graveyard_count/1,
      &parse_if_battlefield_creatures/1,
      &parse_if_total_power/1,
      &parse_if_creature_power/1,
      &parse_if_control_subtype/1,
      &parse_if_hand_or_exile/1,
      &parse_if_existential_player/1
    ]

    Enum.find_value(parsers, {:error, {:invalid_if_condition, raw}}, & &1.(trimmed))
  end

  defp parse_if_hand_or_exile("if " <> rest), do: parse_hand_or_exile_condition(rest)
  defp parse_if_hand_or_exile(_), do: nil

  defp parse_if_existential_player("if " <> rest), do: parse_existential_player_condition(rest)
  defp parse_if_existential_player(_), do: nil

  defp parse_hand_or_exile_condition("you have no cards in hand"),
    do: {:ok, {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, 0}}

  defp parse_hand_or_exile_condition("an opponent has no cards in hand"),
    do: {:ok, :any_opponent_has_no_cards_in_hand}

  defp parse_hand_or_exile_condition("you have a card in hand"),
    do: {:ok, {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, 1}}

  defp parse_hand_or_exile_condition("you own a card in exile"),
    do: {:ok, {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :you}]}}}}

  defp parse_hand_or_exile_condition("an opponent owns a card in exile"),
    do: {:ok, {:exists, {:objects_in, :exile, {:and, [:card, {:owner, :opponent}]}}}}

  defp parse_hand_or_exile_condition(rest) do
    cond do
      match = Regex.run(~r/\Ayou have ([a-z]+|[1-9][0-9]*) or more cards in hand\z/, rest) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok, {:cmp, :gte, {:count, {:objects_in, :your_hand, :card}}, n}}
        end

      match = Regex.run(~r/\Ayou have ([a-z]+|[1-9][0-9]*) or fewer cards in hand\z/, rest) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok, {:cmp, :lte, {:count, {:objects_in, :your_hand, :card}}, n}}
        end

      match =
          Regex.run(~r/\Ayou have exactly ([a-z]+|[1-9][0-9]*) cards in (?:your )?hand\z/, rest) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok, {:cmp, :eq, {:count, {:objects_in, :your_hand, :card}}, n}}
        end

      true ->
        nil
    end
  end

  defp parse_opponent_hand_condition("if that player has no cards in hand", _raw) do
    {:ok, {:cmp, :eq, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 0}}
  end

  defp parse_opponent_hand_condition(trimmed, raw) do
    cond do
      match =
          Regex.run(
            ~r/\Aif that player has ([a-z]+|[1-9][0-9]*) or fewer cards in hand\z/,
            trimmed
          ) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok, {:cmp, :lte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, n}}
        end

      match =
          Regex.run(
            ~r/\Aif that player has ([a-z]+|[1-9][0-9]*) or more cards in hand\z/,
            trimmed
          ) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok, {:cmp, :gte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, n}}
        end

      true ->
        {:error, {:invalid_opponent_hand_condition, raw}}
    end
  end

  defp parse_if_control_count(trimmed) do
    with [_, n_raw, noun] <-
           Regex.run(
             ~r/^if you control ([a-z]+|[1-9][0-9]*) or more (creatures|lands|artifacts|enchantments|permanents)$/,
             trimmed
           ) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        base_pred = Map.fetch!(@plural_perm_noun_map, noun)
        pred = append_controller_you(base_pred)
        {:ok, {:cmp, :gte, {:count, {:objects_in, :battlefield, pred}}, n}}
      end
    end
  end

  defp parse_if_gained_life(trimmed) do
    with [_, n_raw] <-
           Regex.run(~r/^if you've gained ([a-z]+|[1-9][0-9]*) or more life this turn$/, trimmed) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        {:ok, {:cmp, :gte, {:life_gained_this_turn, :controller}, n}}
      end
    end
  end

  defp parse_if_graveyard_count(trimmed) do
    with [_, n_raw] <-
           Regex.run(
             ~r/^if there are ([a-z]+|[1-9][0-9]*) or more cards in your graveyard$/,
             trimmed
           ) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        {:ok, {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}}
      end
    end
  end

  defp parse_if_battlefield_creatures(trimmed) do
    with [_, n_raw] <-
           Regex.run(
             ~r/^if there are ([a-z]+|[1-9][0-9]*) or more creatures on the battlefield$/,
             trimmed
           ) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        {:ok,
         {:cmp, :gte,
          {:count, {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}}, n}}
      end
    end
  end

  defp parse_if_total_power(trimmed) do
    with [_, n_str] <-
           Regex.run(
             ~r/^if creatures you control have total power ([1-9][0-9]*) or greater$/,
             trimmed
           ) do
      n = String.to_integer(n_str)

      {:ok,
       {:cmp, :gte,
        {:sum_stat, :power,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, n}}
    end
  end

  defp parse_if_creature_power(trimmed) do
    with [_, det, n_str] <-
           Regex.run(
             ~r/^if you control (another|a) creature with power ([1-9][0-9]*) or greater$/,
             trimmed
           ) do
      n = String.to_integer(n_str)

      parts =
        det_other_prefix(det) ++
          [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]

      {:ok, {:exists, {:objects_in, :battlefield, {:and, parts}}}}
    end
  end

  defp parse_if_control_subtype(trimmed) do
    with [_, det, subtype] <-
           Regex.run(~r/^if you control (another|an|a) (Time Lord|[A-Z][A-Za-z'’-]*)$/u, trimmed) do
      if CreatureTypes.member?(subtype) do
        preds = det_other_prefix(det) ++ [{:subtype, subtype}, {:controller, :you}]
        {:ok, {:exists, {:objects_in, :battlefield, {:and, preds}}}}
      else
        {:error, {:unknown_creature_type_in_condition, subtype}}
      end
    end
  end

  defp parse_static_condition("your life total is greater than your starting life total", _raw) do
    {:ok, {:cmp, :gt, {:life_total, :controller}, {:starting_life, :controller}}}
  end

  defp parse_static_condition(trimmed, raw) do
    parsers = [
      &parse_sc_life_above_starting/1,
      &parse_sc_colored_permanent/1,
      &parse_sc_life_at_least/1,
      &parse_sc_gy_instant_sorcery/1,
      &parse_sc_control_subtype/1,
      &parse_sc_gy_cards/1,
      &parse_sc_self_counters/1,
      &parse_hand_or_exile_condition/1,
      &parse_static_existential_player_condition/1
    ]

    Enum.find_value(parsers, {:error, {:invalid_static_condition, raw}}, & &1.(trimmed))
  end

  defp parse_sc_life_above_starting(trimmed) do
    with [_, n_str] <-
           Regex.run(
             ~r/^your life total is at least ([1-9][0-9]*) greater than your starting life total$/,
             trimmed
           ) do
      n = String.to_integer(n_str)
      {:ok, {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, n}}}
    end
  end

  defp parse_sc_colored_permanent(trimmed) do
    with [_, color_str] <-
           Regex.run(~r/^any player controls a (white|blue|black|red|green) permanent$/, trimmed) do
      color = Map.fetch!(@card_color_map, color_str)
      {:ok, {:exists, {:objects_in, :battlefield, {:and, [:permanent, {:color, color}]}}}}
    end
  end

  defp parse_sc_life_at_least(trimmed) do
    with [_, n_str] <- Regex.run(~r/^you have ([1-9][0-9]*) or more life$/, trimmed) do
      {:ok, {:cmp, :gte, {:life_total, :controller}, String.to_integer(n_str)}}
    end
  end

  defp parse_sc_gy_instant_sorcery(trimmed) do
    with [_, n_raw] <-
           Regex.run(
             ~r/^there are ([a-z]+|[1-9][0-9]*) or more instant and\/or sorcery cards in your graveyard$/,
             trimmed
           ) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        {:ok,
         {:cmp, :gte,
          {:count,
           {:objects_in, :your_graveyard,
            {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}}, n}}
      end
    end
  end

  defp parse_sc_control_subtype(trimmed) do
    with [_, subtype] <-
           Regex.run(~r/^you control (?:an|a) (Time Lord|[A-Z][A-Za-z'’-]*)$/u, trimmed) do
      if CreatureTypes.member?(subtype) do
        {:ok,
         {:exists,
          {:objects_in, :battlefield,
           {:and, [:permanent, {:subtype, subtype}, {:controller, :you}]}}}}
      else
        {:error, {:unknown_creature_type_in_condition, subtype}}
      end
    end
  end

  defp parse_sc_gy_cards(trimmed) do
    with [_, n_raw] <-
           Regex.run(
             ~r/^there are ([a-z]+|[1-9][0-9]*) or more cards in your graveyard$/,
             trimmed
           ) do
      with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
        {:ok, {:cmp, :gte, {:count, {:objects_in, :your_graveyard, :card}}, n}}
      end
    end
  end

  defp parse_sc_self_counters(trimmed) do
    rx =
      Regex.compile!(
        "^\\{SELF\\} has ([a-z]+|[1-9][0-9]*) or more (" <>
          @counter_kind_frag <> ") counters on it$"
      )

    with [_, n_raw, kind_raw] <- Regex.run(rx, trimmed),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}),
         {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
      {:ok, {:cmp, :gte, {:object_stat, {:counters, kind}, :self}, n}}
    else
      _ -> nil
    end
  end

  defp decode_type_phrase_captures(captures, raw) do
    [_, p_str, t_str, color_str, sub_str, ct_after_sub, ct_only] =
      captures ++ List.duplicate("", 7 - length(captures))

    ct_str = if ct_after_sub != "", do: ct_after_sub, else: ct_only

    with {:ok, colors} <- parse_optional_type_phrase_colors(color_str),
         {:ok, subtypes} <- parse_optional_type_phrase_subtypes(sub_str),
         {:ok, card_types} <- parse_type_phrase_card_types(ct_str),
         :ok <- creature_types_correlate(subtypes, card_types, raw),
         {:ok, pt} <- parse_type_phrase_pt(p_str, t_str, card_types, raw) do
      {:ok, %{pt: pt, colors: colors, subtypes: subtypes, card_types: card_types}}
    end
  end

  defp parse_optional_type_phrase_colors(""), do: {:ok, nil}
  defp parse_optional_type_phrase_colors(color_str), do: parse_color_list(color_str)

  defp parse_optional_type_phrase_subtypes(""), do: {:ok, []}
  defp parse_optional_type_phrase_subtypes(sub_str), do: CreatureTypes.parse_list(sub_str)

  defp parse_type_phrase_pt("", _t_str, _card_types, _raw), do: {:ok, nil}

  defp parse_type_phrase_pt(p_str, t_str, card_types, raw) do
    if card_types != [] and :creature not in card_types do
      {:error, {:pt_on_noncreature_type_phrase, raw}}
    else
      {:ok, {String.to_integer(p_str), String.to_integer(t_str)}}
    end
  end

  defp parse_copy_exceptions_with_trace(raw, slot_ctx) do
    trimmed = String.trim(raw)

    parsers = [
      &parse_copy_exc_in_addition_ability/3,
      &parse_copy_exc_in_addition_keywords/3,
      &parse_copy_exc_in_addition_types/3,
      &parse_copy_exc_replace_type_ability/3,
      &parse_copy_exc_kw_and_ability/3,
      &parse_copy_exc_ability_only/3,
      &parse_copy_exc_keywords_only/3,
      &parse_copy_exc_pt_only/3
    ]

    Enum.find_value(parsers, {:error, {:invalid_copy_exceptions, raw}}, fn parser ->
      parser.(trimmed, slot_ctx, raw)
    end)
  end

  defp parse_copy_exc_in_addition_ability(trimmed, slot_ctx, raw) do
    with [_, tp_str, ab_raw] <-
           Regex.run(
             ~r/\Ait's (.+) in addition to its other types and it has "([^"\n]+)"\z/u,
             trimmed
           ) do
      with {:ok, base_exc} <- parse_copy_exception_type_phrase(tp_str, false, slot_ctx, raw),
           {:ok, compiled, ab_trace} <-
             match_copy_exception_ability_with_trace(ab_raw, slot_ctx, raw) do
        {:ok, Map.put(base_exc, :add_abilities, [compiled]), ab_trace}
      end
    end
  end

  defp parse_copy_exc_in_addition_keywords(trimmed, slot_ctx, raw) do
    with [_, tp_str, kw_str] <-
           Regex.run(
             ~r/\Ait's (.+) in addition to its other types and it has (.+)\.\z/u,
             trimmed
           ) do
      with {:ok, base_exc} <- parse_copy_exception_type_phrase(tp_str, false, slot_ctx, raw),
           {:ok, kws, kw_trace} <-
             parse_nested_or_plain_with_trace(:keyword_list, kw_str, slot_ctx) do
        {:ok, Map.put(base_exc, :add_keywords, kws), kw_trace}
      end
    end
  end

  defp parse_copy_exc_in_addition_types(trimmed, slot_ctx, raw) do
    with [_, tp_str | rest] <-
           Regex.run(~r/\Ait's (.+) in addition to its other (creature )?types\.\z/u, trimmed) do
      creature_only? = rest == ["creature "]

      with {:ok, base_exc} <-
             parse_copy_exception_type_phrase(tp_str, creature_only?, slot_ctx, raw) do
        {:ok, base_exc, empty_trace()}
      end
    end
  end

  defp parse_copy_exc_replace_type_ability(trimmed, slot_ctx, raw) do
    with [_, ct_str, ab_raw] <-
           Regex.run(
             ~r/\Ait's an? (artifact|enchantment|land|creature) and it has "([^"\n]+)"\z/,
             trimmed
           ) do
      ct = String.to_existing_atom(ct_str)

      with {:ok, compiled, ab_trace} <-
             match_copy_exception_ability_with_trace(ab_raw, slot_ctx, raw) do
        {:ok, %{replace_types: [ct], add_abilities: [compiled]}, ab_trace}
      end
    end
  end

  defp parse_copy_exc_kw_and_ability(trimmed, slot_ctx, raw) do
    with [_, kw_str, ab_raw] <- Regex.run(~r/\Ait has (.+) and "([^"\n]+)"\z/, trimmed) do
      with {:ok, kws, kw_trace} <-
             parse_nested_or_plain_with_trace(:keyword_list, kw_str, slot_ctx),
           {:ok, compiled, ab_trace} <-
             match_copy_exception_ability_with_trace(ab_raw, slot_ctx, raw) do
        {:ok, %{add_keywords: kws, add_abilities: [compiled]}, merge_traces(kw_trace, ab_trace)}
      end
    end
  end

  defp parse_copy_exc_ability_only(trimmed, slot_ctx, raw) do
    with [_, ab_raw] <- Regex.run(~r/\Ait has "([^"\n]+)"\z/, trimmed) do
      with {:ok, compiled, ab_trace} <-
             match_copy_exception_ability_with_trace(ab_raw, slot_ctx, raw) do
        {:ok, %{add_abilities: [compiled]}, ab_trace}
      end
    end
  end

  defp parse_copy_exc_keywords_only(trimmed, slot_ctx, _raw) do
    with [_, kw_str] <- Regex.run(~r/\Ait has (.+)\.\z/, trimmed) do
      with {:ok, kws, kw_trace} <-
             parse_nested_or_plain_with_trace(:keyword_list, kw_str, slot_ctx) do
        {:ok, %{add_keywords: kws}, kw_trace}
      end
    end
  end

  defp parse_copy_exc_pt_only(trimmed, slot_ctx, _raw) do
    with [_, pt_str] <-
           Regex.run(~r/\Ait's ((?:0|[1-9][0-9]*)\/(?:0|[1-9][0-9]*))\.\z/, trimmed) do
      with {:ok, pt} <- parse_value(:pt_set, pt_str, slot_ctx) do
        {:ok, %{set_pt: pt}, empty_trace()}
      end
    end
  end

  defp parse_copy_exception_type_phrase(tp_str, creature_only?, slot_ctx, raw) do
    case parse_value(:type_phrase, tp_str, slot_ctx) do
      {:ok, %{pt: nil, colors: nil, card_types: cts, subtypes: sts}}
      when (cts != [] or sts != []) and (not creature_only? or (cts == [] and sts != [])) ->
        exc =
          %{}
          |> then(&if(cts != [], do: Map.put(&1, :add_types, cts), else: &1))
          |> then(&if(sts != [], do: Map.put(&1, :add_subtypes, sts), else: &1))

        {:ok, exc}

      _ ->
        {:error, {:invalid_copy_exception_type_phrase, tp_str, raw}}
    end
  end

  defp match_copy_exception_ability_with_trace(ab_raw, slot_ctx, raw) do
    case Map.get(slot_ctx, :library) do
      nil ->
        {:error, {:missing_library_for_copy_exceptions, raw}}

      library ->
        case match_copy_exception_ability(library, ab_raw) do
          [{compiled, meta}] -> {:ok, compiled, trace_from_meta(meta)}
          _ -> {:error, {:invalid_copy_exception_ability, raw}}
        end
    end
  end

  defp match_copy_exception_ability(library, ab_raw) do
    ab_trimmed = String.trim(ab_raw)
    base_text = normalize_granted_ability_text(ab_trimmed)

    case match_copy_exception_ability_text(library, ab_raw, base_text) do
      [] ->
        if String.ends_with?(base_text, ".") do
          match_copy_exception_ability_text(
            library,
            ab_raw,
            String.trim_trailing(base_text, ".")
          )
        else
          []
        end

      found ->
        found
    end
  end

  defp match_copy_exception_ability_text(library, ab_raw, text) do
    norm_ab = %NormalizedAbility{line: 1, raw: ab_raw, text: text, bullets: nil}

    library
    |> Matcher.all_matches(norm_ab, spell_card?: false)
    |> Enum.filter(fn {ab, _} -> valid_grantable_ability?(ab) end)
  end

  defp normalize_granted_ability_text(trimmed) do
    unbracketed = Regex.replace(~r/\A\[(0|[+−-][1-9][0-9]*)\]:/u, trimmed, "\\1:")
    with_dot = if String.ends_with?(unbracketed, "."), do: unbracketed, else: unbracketed <> "."
    Normalizer.normalize_self_nouns(with_dot)
  end

  defp match_granted_ability_with_meta(library, trimmed) do
    text = normalize_granted_ability_text(trimmed)

    matches =
      case match_granted_ability_text(library, text) do
        [] ->
          if String.ends_with?(text, ".") do
            match_granted_ability_text(library, String.trim_trailing(text, "."))
          else
            []
          end

        found ->
          found
      end

    case matches do
      [{compiled, meta}] ->
        {:ok, Map.delete(compiled, :text) |> Map.put(:text, trimmed), meta}

      [] ->
        {:error, {:unsupported_granted_ability, trimmed}}

      _ ->
        {:error, {:ambiguous_granted_ability, trimmed, length(matches)}}
    end
  end

  defp match_granted_ability_text(library, text) do
    norm_ab = %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}

    library
    |> Matcher.all_matches(norm_ab, spell_card?: false, allow_grantor?: true)
    |> Enum.filter(fn {ab, _} -> valid_grantable_ability?(ab) end)
  end

  defp match_token_ability_with_meta(library, trimmed) do
    candidates =
      if String.ends_with?(trimmed, ".") do
        [trimmed]
      else
        [trimmed, trimmed <> "."]
      end

    matches =
      Enum.find_value(candidates, [], fn candidate ->
        text = Normalizer.normalize_self_nouns(candidate)
        norm_ab = %NormalizedAbility{line: 1, raw: text, text: text, bullets: nil}

        found =
          library
          |> Matcher.all_matches(norm_ab, spell_card?: false)
          |> Enum.filter(fn {ab, _} -> valid_token_ability?(ab) end)

        if found != [], do: found, else: nil
      end)

    case matches do
      [{compiled, meta}] ->
        {:ok, [compiled], meta}

      [] ->
        {:error, {:unsupported_token_ability, trimmed}}

      _ ->
        {:error, {:ambiguous_token_ability, trimmed, length(matches)}}
    end
  end

  defp match_station_body_with_meta(library, trimmed) do
    norm_ab = %NormalizedAbility{line: 1, raw: trimmed, text: trimmed, bullets: nil}

    matches =
      library
      |> Matcher.all_matches(norm_ab, spell_card?: false, station_card?: false)
      |> Enum.reject(fn {ab, _} -> Map.get(ab, :kind) == :station_striation end)

    case matches do
      [{compiled, meta}] ->
        {:ok, [compiled], meta}

      [] ->
        {:error, {:unsupported_station_body, trimmed}}

      _ ->
        {:error, {:ambiguous_station_body, trimmed, length(matches)}}
    end
  end

  defp valid_emblem_ability?(ab) when is_map(ab) do
    Map.get(ab, :kind) in @emblem_ability_kinds and
      not Map.get(ab, :equip?, false) and
      not loyalty_ability?(ab) and
      not self_replacement_ability?(ab) and
      not emblem_permanent_only_ability?(ab) and
      battlefield_source_zones?(ab)
  end

  defp valid_emblem_ability?(_), do: false

  # CR 114.5: An emblem is neither a card nor a permanent, so it cannot tap, sacrifice
  # itself, be attached, or have permanent-only self triggers/filters.
  defp emblem_permanent_only_ability?(%{kind: :activated, cost: cost}) when is_list(cost) do
    Enum.any?(cost, fn
      :tap -> true
      {:sacrifice, :self} -> true
      {:discard, :self} -> true
      {:return_to_hand, :self} -> true
      {:exile, :self} -> true
      {:exile_from_graveyard, :self} -> true
      {:add_counters, :self, _, _} -> true
      {:remove_counters, :self, _, _} -> true
      _ -> false
    end)
  end

  defp emblem_permanent_only_ability?(%{kind: :static, filter: filter} = ab) do
    ir_references_permanent_self_or_attached?(filter) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :modifications)) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :condition))
  end

  defp emblem_permanent_only_ability?(%{kind: :static_group, statics: subs}) when is_list(subs),
    do: Enum.any?(subs, &emblem_permanent_only_ability?/1)

  defp emblem_permanent_only_ability?(%{kind: :triggered, filter: :self}), do: true

  defp emblem_permanent_only_ability?(%{kind: :triggered, filter: filter} = ab) do
    ir_references_permanent_self_or_attached?(filter) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :condition)) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :trigger_condition))
  end

  defp emblem_permanent_only_ability?(%{kind: kind} = ab)
       when kind in [:replacement, :prevention] do
    ir_references_permanent_self_or_attached?(Map.get(ab, :pattern)) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :modification)) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :condition)) or
      ir_references_permanent_self_or_attached?(Map.get(ab, :applies_to))
  end

  defp emblem_permanent_only_ability?(_), do: false

  defp ir_references_permanent_self_or_attached?(f)
       when f in [:self, :other, :attached, :enchanted_object, :equipped_creature],
       do: true

  defp ir_references_permanent_self_or_attached?({:grant_ability, _inner}), do: false

  defp ir_references_permanent_self_or_attached?(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.any?(&ir_references_permanent_self_or_attached?/1)
  end

  defp ir_references_permanent_self_or_attached?(list) when is_list(list) do
    Enum.any?(list, &ir_references_permanent_self_or_attached?/1)
  end

  defp ir_references_permanent_self_or_attached?(map) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> Enum.any?(&ir_references_permanent_self_or_attached?/1)
  end

  defp ir_references_permanent_self_or_attached?(_), do: false

  defp valid_grantable_ability?(ab) when is_map(ab) do
    Map.get(ab, :kind) in @grantable_ability_kinds and
      not Map.get(ab, :equip?, false) and
      not self_replacement_ability?(ab) and
      battlefield_source_zones?(ab)
  end

  defp valid_grantable_ability?(_), do: false

  # Tokens may carry characteristic-defining static abilities (CR 604.3) whose
  # `source_zones` extend beyond `:battlefield` (e.g., */* power/toughness or changeling).
  defp valid_token_ability?(ab) when is_map(ab) do
    Map.get(ab, :kind) in @grantable_ability_kinds and
      not loyalty_ability?(ab) and
      not self_replacement_ability?(ab) and
      (battlefield_source_zones?(ab) or cda_static_ability?(ab))
  end

  defp valid_token_ability?(_), do: false

  defp cda_static_ability?(%{kind: :static_group, statics: [_ | _] = subs}) do
    Enum.all?(subs, &cda_static_ability?/1)
  end

  defp cda_static_ability?(%{kind: :static, filter: :self, modifications: [_ | _] = mods} = ab) do
    zones = Map.get(ab, :source_zones, [:battlefield])

    is_list(zones) and :battlefield in zones and
      Enum.all?(mods, fn
        {:layer7a, {:set_pt_cda, _}} -> true
        {:layer7a, {:set_pt_cda_pair, _, _}} -> true
        {:layer7a, {:set_cda_power, _}} -> true
        {:layer4, {:type_change, %{all_creature_types?: true}}} -> true
        _ -> false
      end)
  end

  defp cda_static_ability?(_), do: false

  defp loyalty_ability?(%{kind: :activated, cost: cost}) when is_list(cost) do
    Enum.any?(cost, &match?({:loyalty, _}, &1))
  end

  defp loyalty_ability?(_), do: false

  defp self_replacement_ability?(%{kind: :replacement, applies_to: :self}), do: true
  defp self_replacement_ability?(_), do: false

  defp battlefield_source_zones?(%{kind: :static_group, statics: subs}) when is_list(subs) do
    Enum.all?(subs, &battlefield_source_zones?/1)
  end

  defp battlefield_source_zones?(ab) when is_map(ab) do
    Characteristics.source_zones(ab) == [:battlefield]
  end

  defp parse_cast_spell_filter("a spell", _raw), do: {:ok, :spell}
  defp parse_cast_spell_filter("a creature spell", _raw), do: {:ok, :creature_spell}

  defp parse_cast_spell_filter("a creature spell that has an Adventure", _raw),
    do: {:ok, {:and, [:spell, {:type, :creature}, :has_adventure]}}

  defp parse_cast_spell_filter("an Adventure spell", _raw),
    do: {:ok, {:and, [:spell, {:subtype, "Adventure"}]}}

  defp parse_cast_spell_filter("an Adventure instant or sorcery spell", _raw),
    do:
      {:ok,
       {:and, [:spell, {:subtype, "Adventure"}, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}

  defp parse_cast_spell_filter("a noncreature spell", _raw), do: {:ok, :noncreature_spell}

  defp parse_cast_spell_filter("an artifact spell", _raw),
    do: {:ok, {:and, [:spell, {:type, :artifact}]}}

  defp parse_cast_spell_filter("an instant or sorcery spell", _raw),
    do: {:ok, {:and, [:spell, {:or, [{:type, :instant}, {:type, :sorcery}]}]}}

  defp parse_cast_spell_filter("a spell of the chosen color", _raw),
    do: {:ok, {:and, [:spell, {:color, {:chosen, :color}}]}}

  defp parse_cast_spell_filter("a spell that targets {SELF}", _raw),
    do: {:ok, {:and, [:spell, {:targets_object, :self}]}}

  defp parse_cast_spell_filter(trimmed, raw) do
    parsers = [
      &parse_csf_noncreature_or_subtype/2,
      &parse_csf_two_color_instant_sorcery/2,
      &parse_csf_two_color_spell/2
    ]

    Enum.find_value(parsers, {:error, {:invalid_cast_spell_filter, raw}}, & &1.(trimmed, raw))
  end

  defp parse_csf_noncreature_or_subtype(trimmed, raw) do
    with [_, st] <-
           Regex.run(~r/^a noncreature or (Time Lord|[A-Z][A-Za-z'’-]*) spell$/u, trimmed) do
      if CreatureTypes.member?(st),
        do: {:ok, {:and, [:spell, {:or, [{:not, {:type, :creature}}, {:subtype, st}]}]}},
        else: {:error, {:invalid_cast_spell_filter, raw}}
    end
  end

  defp parse_csf_two_color_instant_sorcery(trimmed, raw) do
    rx =
      ~r/\Aa (white|blue|black|red|green) or (white|blue|black|red|green) instant or sorcery spell\z/

    with [_, c1_s, c2_s] <- Regex.run(rx, trimmed) do
      build_two_color_spell_filter(
        c1_s,
        c2_s,
        [{:or, [{:type, :instant}, {:type, :sorcery}]}],
        raw
      )
    end
  end

  defp parse_csf_two_color_spell(trimmed, raw) do
    rx = ~r/\Aa (white|blue|black|red|green) or (white|blue|black|red|green) spell\z/

    with [_, c1_s, c2_s] <- Regex.run(rx, trimmed) do
      build_two_color_spell_filter(c1_s, c2_s, [], raw)
    end
  end

  defp build_two_color_spell_filter(c1_s, c2_s, extra_preds, raw) do
    c1 = Map.fetch!(@card_color_map, c1_s)
    c2 = Map.fetch!(@card_color_map, c2_s)

    if c1 == c2 do
      {:error, {:duplicate_color_in_cast_spell_filter, raw}}
    else
      {:ok, {:and, [:spell, {:or, [{:color, c1}, {:color, c2}]} | extra_preds]}}
    end
  end

  # CR 205.3d: an object can't have a subtype that doesn't correspond to one of its
  # types; the phrase's subtypes are creature types, so a phrase naming card types must
  # name creature (or kindred). With no card type named, the object's own types stay.
  defp creature_types_correlate([], _card_types, _raw), do: :ok
  defp creature_types_correlate(_subtypes, [], _raw), do: :ok

  defp creature_types_correlate(subtypes, card_types, raw) do
    if Enum.any?(card_types, &(&1 in [:creature, :kindred])),
      do: :ok,
      else: {:error, {:uncorrelated_subtypes, subtypes, card_types, raw}}
  end

  # "another nontoken non-Human creature you control" → its predicate parts.
  defp permanent_trigger_pred(det, nontok, non_sub, noun) do
    type_parts =
      case Map.fetch!(@permanent_noun_map, noun) do
        nil -> []
        type_pred -> [type_pred]
      end

    parts =
      [:permanent] ++
        if(det == "another", do: [:other], else: []) ++
        if(nontok == "nontoken", do: [:nontoken], else: []) ++
        if(non_sub == "", do: [], else: [{:not, {:subtype, non_sub}}]) ++
        type_parts ++ [{:controller, :you}]

    case parts do
      [single] -> single
      many -> {:and, many}
    end
  end

  defp parse_type_phrase_card_types(""), do: {:ok, []}

  defp parse_type_phrase_card_types(str) do
    str
    |> String.split(" ")
    |> Enum.reduce_while({:ok, []}, fn word, {:ok, acc} ->
      case add_unique_card_type(word, acc, str) do
        {:ok, next_acc} -> {:cont, {:ok, next_acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp add_unique_card_type(word, acc, str) do
    case Map.fetch(@type_phrase_card_types, word) do
      {:ok, t} ->
        if t in acc, do: {:error, {:duplicate_card_type, str}}, else: {:ok, acc ++ [t]}

      :error ->
        {:error, {:invalid_card_type, word}}
    end
  end

  @doc """
  Returns a type-valid synthetic IR sample for `type`, used by
  `Preme.Templates.Checker` to validate every template against
  `Preme.IR.Validator`.

  `idx` (default `0`) varies generated values when a single pattern declares
  multiple slots of the same type (for example, distinct positive integers, mana
  symbols, predefined tokens, counter kinds, or turn steps).

  For target-allocating slots (such as `:spell_subject`, `:damage_subject`,
  `:divide_targets`, and `:player_controlled_mass_subject`), returns the
  post-allocation IR shape expected by `Preme.IR.Validator` (e.g. `{:slot, :t1}`
  or `{{:type, :land}, :controller}`) rather than the pre-allocation descriptor
  emitted by `parse_value/3`.
  """
  @spec sample_value(atom(), non_neg_integer()) :: term()
  def sample_value(type, idx \\ 0)
  def sample_value(:pos_number, idx), do: idx + 1
  def sample_value(:number, idx), do: idx
  def sample_value(:singular_one, _idx), do: 1
  def sample_value(:plural_number, idx), do: idx + 2

  def sample_value(:mana_symbol, idx) do
    types = Preme.ManaTypes.types()
    Enum.at(types, rem(idx, length(types)))
  end

  def sample_value(:mana_symbols, idx) do
    %{sample_value(:mana_symbol, idx) => 1}
  end

  def sample_value(:mana_cost, _idx), do: %{generic: 1}
  def sample_value(:cost_list, _idx), do: [{:pay_life, 2}]
  def sample_value(:ward_cost_list, _idx), do: [{:mana, %{generic: 2}}]
  def sample_value(:loyalty_cost, _idx), do: 1
  def sample_value(:mode_count, _idx), do: 1
  def sample_value(:color, _idx), do: :black
  def sample_value(:creature_type, _idx), do: "Pirate"
  def sample_value(:player_subject, _idx), do: :controller
  def sample_value(:player_plural_subject, _idx), do: :controller
  def sample_value(:player_singular_subject, _idx), do: :each_opponent
  def sample_value(:single_player_singular_subject, _idx), do: :triggering_player
  def sample_value(:object_subject, _idx), do: :self

  def sample_value(:plural_object_subject, _idx),
    do: {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}

  def sample_value(:plural_creature_target_subject, _idx), do: {:slot, :t1}

  def sample_value(:attached_creature_subject, _idx),
    do: {:and, [:attached, {:type, :creature}]}

  def sample_value(:spell_subject, _idx), do: {:slot, :t1}
  def sample_value(:damage_subject, _idx), do: {:slot, :t1}
  def sample_value(:prevention_target, _idx), do: {:slot, :t1}
  def sample_value(:static_singular, _idx), do: :self
  def sample_value(:static_single_ref, _idx), do: :self

  def sample_value(:static_plural, _idx),
    do: {:and, [:permanent, {:type, :creature}, {:controller, :you}]}

  def sample_value(:enchant_filter, _idx), do: {:and, [:permanent, {:type, :creature}]}
  def sample_value(:pt_mod, _idx), do: {1, 1}
  def sample_value(:duration, _idx), do: :until_end_of_turn
  def sample_value(:keyword_list, _idx), do: [:flying]
  def sample_value(:predefined_token, idx), do: Enum.at([:treasure, :food], rem(idx, 2))
  def sample_value(:counter_kind, idx), do: Enum.at(["+1/+1", "stun"], rem(idx, 2))
  def sample_value(:step_name, idx), do: Enum.at([:upkeep, :end_step], rem(idx, 2))

  def sample_value(:permanent_trigger_filter, _idx) do
    {:predicate, {:and, [{:type, :creature}, {:controller, :you}]}}
  end

  def sample_value(:if_condition, _idx), do: {:attacked_this_turn, :controller}

  def sample_value(:self_dies_condition, _idx),
    do: {:not, {:lki_matches, :self, {:subtype, "Elf"}}}

  def sample_value(:static_condition, _idx), do: :during_your_turn

  def sample_value(:self_condition, _idx),
    do: {:cmp, :gte, {:object_stat, {:counters, "+1/+1"}, :self}, 3}

  def sample_value(:dynamic_value, _idx), do: {:life_total, :controller}

  def sample_value(:quoted_ability, _idx) do
    %{
      id: {:line, 1},
      line: 1,
      kind: :static,
      filter: {:and, [:permanent, {:type, :creature}, {:controller, :you}]},
      modifications: [{:layer7c, {:modify_pt, {1, 1}}}],
      source_zones: [:command]
    }
  end

  def sample_value(:card_filter, _idx), do: {:and, [{:supertype, :basic}, {:type, :land}]}

  def sample_value(:type_phrase, _idx),
    do: %{pt: nil, colors: nil, subtypes: ["Angel"], card_types: []}

  def sample_value(:pt_set, _idx), do: {1, 1}
  def sample_value(type, _idx) when type in @closed_types, do: Map.fetch!(@closed_samples, type)

  def sample_value(:delayed_body, _idx),
    do: %{
      targets: [],
      effect: {:draw_cards, :controller, 1},
      text: "draw a card."
    }

  def sample_value(:proper_name, _idx), do: "Proper Name"
  def sample_value(:player_keyword, _idx), do: :hexproof

  def sample_value(:granted_ability, _idx) do
    %{
      id: {:line, 1},
      line: 1,
      kind: :activated,
      cost: [:tap],
      targets: [],
      effect: {:add_mana, %{C: 1}, 1},
      source_zones: [:battlefield]
    }
  end

  def sample_value(:creature_token_spec, _idx) do
    %{power: 1, toughness: 1, colors: [:green], types: [:creature], subtypes: ["Elf"]}
  end

  def sample_value(:spell_cost_filter, _idx), do: {:subtype, "Dragon"}
  def sample_value(:living_swap_type, _idx), do: :creature

  def sample_value(:additional_cost, _idx),
    do: %{id: :discard, cost: [{:discard, :any, 1}]}

  def sample_value(:for_each_value, _idx),
    do: {:count, {:objects_in, :your_graveyard, {:and, [:card, {:type, :creature}]}}}

  def sample_value(:mass_object_subject, _idx),
    do: {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}

  def sample_value(:mass_creature_subject, _idx),
    do: {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}]}}

  def sample_value(:stack_object_subject, _idx), do: {:slot, :t1}
  def sample_value(:keyword, _idx), do: :flash

  def sample_value(:reflexive_body, _idx) do
    %{
      targets: [],
      effect: {:modify_counters, :add, :self, "+1/+1", :x},
      text: "put X +1/+1 counters on {SELF}."
    }
  end

  def sample_value(:cast_spell_filter, _idx), do: :noncreature_spell
  def sample_value(:gy_return_subject, _idx), do: {:slot, :t1}
  def sample_value(:gy_exile_subject, _idx), do: {:slot, :t1}
  def sample_value(:gy_exile_single_subject, _idx), do: {:slot, :t1}
  def sample_value(:gy_cast_subject, _idx), do: {:slot, :t1}
  def sample_value(:multi_target_object_subject, _idx), do: {:slot, :t1}
  def sample_value(:anaphoric_subject, _idx), do: :self
  def sample_value(:plural_anaphoric_subject, _idx), do: :self
  def sample_value(:player_controlled_mass_subject, _idx), do: {{:type, :land}, :controller}
  def sample_value(:possessive_anaphoric_subject, _idx), do: :self
  def sample_value(:permanent_subtype, _idx), do: "Gate"
  def sample_value(:planeswalker_subtype, _idx), do: "Ajani"
  def sample_value(:plural_subtype, _idx), do: "Gate"
  def sample_value(:spell_subtype, _idx), do: "Arcane"
  def sample_value(:copy_exceptions, _idx), do: %{add_subtypes: ["Nightmare"]}
  def sample_value(:divide_targets, _idx), do: {:slot, :t1}
  def sample_value(:divide_creature_targets, _idx), do: {:slot, :t1}
  def sample_value(:mana_restriction, _idx), do: {:and, [:spell, {:subtype, "Angel"}]}
  def sample_value(:subtype_list, _idx), do: ["Human", "Faerie", "Detective"]

  def sample_value(:token_ability, _idx),
    do: [
      %{
        id: {:line, 1},
        line: 1,
        kind: :static,
        filter: :self,
        modifications: [{:rule, :cant_block}]
      }
    ]

  def sample_value(:station_body, _idx),
    do: [%{id: {:line, 1}, line: 1, kind: :keyword, keywords: [:flying]}]

  def sample_value(:hand_reveal_card, _idx), do: {:subtype, "Elemental"}

  def sample_value(:hand_card_filter, _idx), do: {:and, [:card, {:not, {:type, :land}}]}

  def sample_value(:mass_singular_subject, _idx),
    do: {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}

  def sample_value(:mass_plural_subject, _idx),
    do: {:objects_in, :battlefield, {:and, [:permanent, {:type, :creature}, :attacking]}}

  def sample_value(:gy_flashback_subject, _idx), do: {:slot, :t1}

  def sample_value(:gy_mass_subject, _idx),
    do: {:objects_in, :all_graveyards, {:and, [:card, {:type, :creature}]}}

  def sample_value(:damageable_creature_subject, _idx), do: {:slot, :t1}

  def sample_value(:while_condition, _idx) do
    {:exists,
     {:objects_in, :battlefield,
      {:and, [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, 4}]}}}
  end

  def sample_value(:search_card_filter, _idx) do
    {:and, [:card, {:or, [{:type, :instant}, {:type, :sorcery}]}, {:mana_value_eq, 1}]}
  end

  def sample_value(:sac_permanent_filter, _idx) do
    {:and, [:permanent, {:type, :land}, {:controller, :you}]}
  end

  def sample_value(:dynamic_pt_mod, _idx), do: {:x, :x}
  def sample_value(:self_graveyard_redirect, idx) when rem(idx, 2) == 0, do: {:redirect, :exile}

  def sample_value(:self_graveyard_redirect, _),
    do: {:redirect, :owner_library, %{reveal?: true, shuffle?: true}}

  def sample_value(:activation_condition, _idx), do: :during_your_turn

  def sample_value(:unless_action, idx) when rem(idx, 2) == 0 do
    %{option: :sacrifice, kind: :sacrifice, filter: :nonland_permanent, count: 1}
  end

  def sample_value(:unless_action, _idx) do
    %{option: :discard, kind: :discard, filter: :card, count: 1}
  end

  def sample_value(:sentence_duration, _idx), do: :until_end_of_your_next_turn
  def sample_value(:unless_condition, _idx), do: {:attacked_this_turn, :controller}
  def sample_value(:gy_exile_multi_subject, _idx), do: {:slot, :t1}
  def sample_value(:landwalk_keyword, _idx), do: :swampwalk
  def sample_value(:cycling_mana_cost, _idx), do: %{generic: 2}
  def sample_value(:cycling_type, _idx), do: {:and, [:card, {:supertype, :basic}, {:type, :land}]}
  def sample_value(:gy_unearth_filter, _idx), do: {:type, :creature}
  def sample_value(:hand_cycling_card_filter, _idx), do: {:type, :creature}
  def sample_value(:protection_quality_list, _idx), do: [{:color, :red}]

  def sample_value(:blocker_attacker_filter, _idx),
    do: {:and, [{:type, :creature}, {:keyword, :flying}]}

  def sample_value(:next_spell_cascade_filter, _idx), do: {:and, [:spell, {:type, :creature}]}
  def sample_value(:choose_own_permanent, _idx), do: {:and, [:permanent, {:type, :land}]}
  def sample_value(:choose_hand_card, _idx), do: {:and, [:card, {:type, :land}]}
  def sample_value(:choose_hand_cards_plural, _idx), do: {:and, [:card, {:type, :creature}]}
  def sample_value(:combat_creature_filter, _idx), do: {:and, [:permanent, {:type, :creature}]}
  def sample_value(:delayed_dies_filter, _idx), do: {:and, [:permanent, {:type, :creature}]}
  def sample_value(:basic_land_type, _idx), do: "Island"
  def sample_value(:self_as_long_as_condition, _idx), do: {:matches, :self, :attacking}
  def sample_value(:energy_amount, _idx), do: 2
  def sample_value(:gy_encore_filter, _idx), do: {:type, :creature}

  def sample_value(:opponent_hand_condition, _idx),
    do: {:cmp, :lte, {:count, {:objects_in, {:hand_of, :triggering_player}, :card}}, 2}

  def sample_value(:signed_x_pt_mod, _idx), do: {:x, :x}
  def sample_value(:x_mana_cost, _idx), do: %{X: 1, generic: 3, U: 1}
  def sample_value(:look_reveal_card_filter, _idx), do: {:type, :creature}
  def sample_value(:prevention_damage_recipient, _idx), do: :controller

  def sample_value(:sentence_if_condition, _idx),
    do:
      {:exists,
       {:objects_in, :battlefield, {:and, [:permanent, {:subtype, "Giant"}, {:controller, :you}]}}}

  def sample_value(:sacrifice_trigger_filter, _idx),
    do: {:predicate, {:and, [:permanent, {:subtype, "Clue"}]}}

  def sample_value(:sacrifice_plural_filter, _idx),
    do: {:predicate, {:and, [:permanent, :token, {:subtype, "Blood"}]}}

  def sample_value(:legendary_trigger_filter, _idx),
    do:
      {:predicate,
       {:and, [:permanent, {:supertype, :legendary}, {:type, :creature}, {:controller, :you}]}}

  def sample_value(:copy_permanent_filter, _idx),
    do: {:and, [:permanent, {:type, :creature}]}

  defp append_controller_you({:and, parts}) when is_list(parts),
    do: {:and, parts ++ [{:controller, :you}]}

  defp append_controller_you(pred), do: {:and, [pred, {:controller, :you}]}

  # --- Regex fragment generation ---

  defp slot_regex_fragment(:pos_number, _subs) do
    words =
      @pos_number_words |> Map.keys() |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")

    "(?:[1-9][0-9]*|(?i:" <> words <> "))"
  end

  defp slot_regex_fragment(:number, _subs) do
    words = @number_words |> Map.keys() |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")
    "(?:0|[1-9][0-9]*|(?i:" <> words <> "))"
  end

  defp slot_regex_fragment(:singular_one, _subs) do
    "(?:1|(?i:one|an|a))"
  end

  defp slot_regex_fragment(:plural_number, _subs) do
    words =
      @plural_number_words |> Map.keys() |> Enum.sort_by(&(-String.length(&1))) |> Enum.join("|")

    "(?:[2-9]|[1-9][0-9]+|(?i:" <> words <> "))"
  end

  defp slot_regex_fragment(:mana_symbol, _subs), do: "\\{[WUBRGC]\\}"
  defp slot_regex_fragment(:mana_symbols, _subs), do: "(?:\\{[WUBRGC]\\})+"

  defp slot_regex_fragment(:mana_cost, _subs),
    do: "(?:\\{(?:[0-9]+|[WUBRGCS]|2/[WUBRG]|W/[UBRG]|U/[WBRG]|B/[WURG]|R/[WUBG]|G/[WUBR])\\})+"

  defp slot_regex_fragment(:cost_list, _subs), do: "[^:\\n]+"
  defp slot_regex_fragment(:ward_cost_list, _subs), do: "[^:\\n.]+"
  defp slot_regex_fragment(:loyalty_cost, _subs), do: "(?:0|[+−-][1-9][0-9]*)"
  defp slot_regex_fragment(:mode_count, _subs), do: "(?:one|two|three|four|five)"
  defp slot_regex_fragment(:color, _subs), do: "(?:white|blue|black|red|green)"
  defp slot_regex_fragment(:creature_type, _subs), do: "(?:Time Lord|[A-Z][A-Za-z'’-]*)"
  defp slot_regex_fragment(:basic_land_type, _subs), do: "(?:Plains|Island|Swamp|Mountain|Forest)"

  defp slot_regex_fragment(:player_subject, slot_ctx) do
    subject_slot_regex(:player_subject, slot_ctx)
  end

  defp slot_regex_fragment(:player_plural_subject, slot_ctx) do
    subject_slot_regex(:player_plural_subject, slot_ctx)
  end

  defp slot_regex_fragment(:player_singular_subject, slot_ctx) do
    "(?:[Ee]ach opponent with no cards in hand|" <>
      subject_slot_regex(:player_singular_subject, slot_ctx) <> ")"
  end

  defp slot_regex_fragment(:single_player_singular_subject, slot_ctx) do
    subject_slot_regex(:single_player_singular_subject, slot_ctx)
  end

  defp slot_regex_fragment(:object_subject, slot_ctx) do
    subject_slot_regex(:object_subject, slot_ctx)
  end

  defp slot_regex_fragment(:plural_object_subject, slot_ctx) do
    subject_slot_regex(:plural_object_subject, slot_ctx)
  end

  defp slot_regex_fragment(:plural_creature_target_subject, slot_ctx) do
    subject_slot_regex(:plural_creature_target_subject, slot_ctx)
  end

  defp slot_regex_fragment(:attached_creature_subject, slot_ctx) do
    subject_slot_regex(:attached_creature_subject, slot_ctx)
  end

  defp slot_regex_fragment(:spell_subject, slot_ctx) do
    subject_slot_regex(:spell_subject, slot_ctx)
  end

  defp slot_regex_fragment(:damage_subject, slot_ctx) do
    subject_slot_regex(:damage_subject, slot_ctx)
  end

  defp slot_regex_fragment(:prevention_target, slot_ctx) do
    "(?:\\{SELF\\}|[Ii]t|" <> subject_slot_regex(:damage_subject, slot_ctx) <> ")"
  end

  defp slot_regex_fragment(:static_singular, slot_ctx) do
    subject_slot_regex(:static_singular, slot_ctx)
  end

  defp slot_regex_fragment(:static_single_ref, slot_ctx) do
    subject_slot_regex(:static_single_ref, slot_ctx)
  end

  defp slot_regex_fragment(:static_plural, slot_ctx) do
    subject_slot_regex(:static_plural, slot_ctx)
  end

  defp slot_regex_fragment(:enchant_filter, slot_ctx) do
    subject_slot_regex(:enchant_filter, slot_ctx)
  end

  defp slot_regex_fragment(:pt_mod, _slot_ctx),
    do: "[+-](?:0|[1-9][0-9]*)/[+-](?:0|[1-9][0-9]*)"

  defp slot_regex_fragment(:duration, _slot_ctx) do
    @duration_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:predefined_token, _subs) do
    @predefined_token_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:counter_kind, _subs), do: "(?:" <> @counter_kind_frag <> ")"

  defp slot_regex_fragment(:step_name, _subs) do
    "(?:upkeep|draw step|end step)"
  end

  defp slot_regex_fragment(:permanent_trigger_filter, slot_ctx) do
    kw_frag = slot_regex_fragment(:keyword, slot_ctx)

    "(?:\\{SELF\\} or another creature you control|\\{SELF\\} or another (?:nontoken )?(?:Time Lord|[A-Z][A-Za-z'’-]*) you control|(?:another|an|a) nontoken (?:Time Lord|[A-Z][A-Za-z'’-]*) you control|(?:another|a) creature you control with power (?:0|[1-9][0-9]*) or (?:greater|less)|(?:another|a) creature you control with " <>
      kw_frag <>
      "|a (?:white|blue|black|red|green) creature you control|a creature an opponent controls|another nontoken creature|(?:another|an|a) (?:nontoken(?:, (?=non-)| ))?(?:non-(?:Time Lord|[A-Z][A-Za-z'’-]*) )?(?:artifact|creature|enchantment|land|planeswalker|permanent) you control|(?:another|an|a) (?:Time Lord|[A-Z][A-Za-z'’-]*) you control)"
  end

  defp slot_regex_fragment(:if_condition, _subs) do
    "if (?:you attacked this turn|a creature died this turn|a permanent left the battlefield under your control this turn|an opponent lost life this turn|it was kicked|it targets a tapped creature|you've gained (?:[a-z]+|[1-9][0-9]*) or more life this turn|there are (?:[a-z]+|[1-9][0-9]*) or more cards in your graveyard|there are (?:[a-z]+|[1-9][0-9]*) or more creatures on the battlefield|creatures you control have total power [1-9][0-9]* or greater|you control (?:[a-z]+|[1-9][0-9]*) or more (?:creatures|lands|artifacts|enchantments|permanents)|you control (?:another|a) creature with power [1-9][0-9]* or greater|you control (?:another|an|a) (?:Time Lord|[A-Z][A-Za-z'’-]*)|" <>
      hand_or_exile_condition_frag() <> "|" <> existential_player_condition_frag() <> ")"
  end

  defp slot_regex_fragment(:while_condition, _subs) do
    "you control a creature with power [1-9][0-9]* or greater"
  end

  defp slot_regex_fragment(:self_dies_condition, _subs) do
    "if it wasn't an? (?:Time Lord|[A-Z][A-Za-z'’-]*)"
  end

  defp slot_regex_fragment(:self_condition, _subs) do
    "has (?:(?:[a-z]+|[1-9][0-9]*) or more (?:" <>
      @counter_kind_frag <>
      ") counters on it|(?:a|an|one|1) (?:" <> @counter_kind_frag <> ") counter on it)"
  end

  defp slot_regex_fragment(:self_as_long_as_condition, subs) do
    "(?:it's attacking|it " <> slot_regex_fragment(:self_condition, subs) <> ")"
  end

  defp slot_regex_fragment(:static_condition, _subs) do
    "(?:your life total is greater than your starting life total|your life total is at least [1-9][0-9]* greater than your starting life total|any player controls a (?:white|blue|black|red|green) permanent|you have [1-9][0-9]* or more life|there are (?:[a-z]+|[1-9][0-9]*) or more instant and/or sorcery cards in your graveyard|there are (?:[a-z]+|[1-9][0-9]*) or more cards in your graveyard|you control (?:an|a) (?:Time Lord|[A-Z][A-Za-z'’-]*)\\b|\\{SELF\\} has (?:[a-z]+|[1-9][0-9]*) or more (?:" <>
      @counter_kind_frag <>
      ") counters on it|" <>
      hand_or_exile_condition_frag() <>
      "|" <> existential_player_condition_frag(include_opponent_color?: false) <> ")"
  end

  defp slot_regex_fragment(:type_phrase, _subs) do
    "(?:a|an) (?:(?:0|[1-9][0-9]*)/(?:0|[1-9][0-9]*) )?(?:" <>
      @tp_colors <>
      " )?(?:" <> @tp_subtypes <> "(?: " <> @tp_card_types <> ")?|" <> @tp_card_types <> ")"
  end

  defp slot_regex_fragment(:pt_set, _subs), do: "(?:0|[1-9][0-9]*)/(?:0|[1-9][0-9]*)"
  defp slot_regex_fragment(:delayed_body, _subs), do: "[^\\n]+"

  defp slot_regex_fragment(type, _subs)
       when type in unquote(@closed_types) do
    @closed_tables
    |> Map.fetch!(type)
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
    |> then(&("(?:" <> &1 <> ")"))
  end

  defp slot_regex_fragment(:proper_name, _subs), do: @proper_name_frag

  defp slot_regex_fragment(:player_keyword, _subs), do: "(?:hexproof|shroud)"

  defp slot_regex_fragment(:granted_ability, _subs), do: "[^\"\\n]+"

  defp slot_regex_fragment(:dynamic_value, _subs) do
    static_alts =
      @dynamic_value_map
      |> Map.keys()
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map(&Regex.escape/1)

    named_alt = "the number of other creatures you control named " <> @proper_name_frag
    subtype_alt = "the number of (?:Time Lords|[A-Z][A-Za-z'’-]*) you control"
    self_power_alt = "\\{SELF\\}'s power"
    snow_spent_alt = "the amount of \\{S\\} spent to cast \\{SELF\\}"

    "(?:" <>
      Enum.join([named_alt, subtype_alt, self_power_alt, snow_spent_alt | static_alts], "|") <>
      ")"
  end

  defp slot_regex_fragment(:for_each_value, _subs) do
    static_alts =
      @for_each_value_map
      |> Map.keys()
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map(&Regex.escape/1)

    attacking_alt = "each attacking (?:Time Lord|[A-Z][A-Za-z'’-]*) you control"
    perm_alt = "each (?:artifact|creature|enchantment|land|planeswalker|permanent) you control"
    "(?:" <> Enum.join([attacking_alt, perm_alt | static_alts], "|") <> ")"
  end

  defp slot_regex_fragment(:spell_cost_filter, _subs) do
    "(?:Artifact, instant, and sorcery spells|Artifact and enchantment spells|Instant and sorcery spells|Legendary creature spells|Noncreature spells|Nonartifact spells|Multicolored spells|Enchantment spells|Artifact spells|Creature spells|Instant spells|Sorcery spells|White spells|Blue spells|Black spells|Red spells|Green spells|Spells|(?:Time Lord|[A-Z][A-Za-z'’-]*) spells and (?:Time Lord|[A-Z][A-Za-z'’-]*) spells|(?:Time Lord|[A-Z][A-Za-z'’-]*) spells)"
  end

  defp slot_regex_fragment(:living_swap_type, _subs) do
    "(?:artifact|creature|enchantment|land|planeswalker)"
  end

  defp slot_regex_fragment(:additional_cost, _subs) do
    ct = "(?:Time Lord|[A-Z][A-Za-z'’-]*)"
    num = "(?:[a-z]+|[1-9][0-9]*)"

    "(?:sacrifice " <>
      num <>
      " creatures|sacrifice (?:a|an) (?:artifact or creature|creature or artifact|creature or enchantment|creature or land|creature or planeswalker|nonland permanent|(?:white|blue|black|red|green) permanent|artifact|creature|enchantment|land|permanent|" <>
      ct <>
      ")|return (?:a|an) (?:permanent|land|creature) you control to its owner's hand|exile a creature you control|exile a (?:creature )?card from your graveyard|exile " <>
      num <>
      " (?:creature )?cards from your graveyard|discard a card at random|discard a land card|discard a card|discard " <>
      num <>
      " cards|put (?:a|an) [^\\n]+? counter on a creature you control|reveal (?:a|an) " <>
      ct <>
      " card from your hand|pay [1-9][0-9]* life|pay (?:\\{[0-9WUBRGCS/]+\\})+)"
  end

  defp slot_regex_fragment(:mass_object_subject, slot_ctx) do
    subject_slot_regex(:mass_object_subject, slot_ctx)
  end

  defp slot_regex_fragment(:mass_creature_subject, slot_ctx) do
    subject_slot_regex(:mass_creature_subject, slot_ctx)
  end

  defp slot_regex_fragment(:stack_object_subject, slot_ctx) do
    subject_slot_regex(:stack_object_subject, slot_ctx)
  end

  defp slot_regex_fragment(:keyword, slot_ctx) do
    kw_lookup = keyword_lookup_map(slot_ctx)
    keys = ["toxic", "backup" | Map.keys(kw_lookup)] |> Enum.uniq()

    case keys do
      [] ->
        "(?!x)x"

      keys ->
        "(?i:" <>
          (keys
           |> Enum.sort_by(&(-String.length(&1)))
           |> Enum.map_join("|", &Regex.escape/1)) <>
          ")"
    end
  end

  defp slot_regex_fragment(:reflexive_body, _subs), do: "[^\\n]+"

  defp slot_regex_fragment(:gy_return_subject, slot_ctx) do
    subject_slot_regex(:gy_return_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_exile_subject, slot_ctx) do
    subject_slot_regex(:gy_exile_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_exile_single_subject, slot_ctx) do
    subject_slot_regex(:gy_exile_single_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_exile_multi_subject, slot_ctx) do
    subject_slot_regex(:gy_exile_multi_subject, slot_ctx)
  end

  defp slot_regex_fragment(:multi_target_object_subject, slot_ctx) do
    subject_slot_regex(:multi_target_object_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_cast_subject, slot_ctx) do
    subject_slot_regex(:gy_cast_subject, slot_ctx)
  end

  defp slot_regex_fragment(:anaphoric_subject, _slot_ctx),
    do: "(?:It|it|That creature|that creature|That permanent|that permanent)"

  defp slot_regex_fragment(:plural_anaphoric_subject, _slot_ctx),
    do: "(?:[Tt]hose creatures|[Tt]hose permanents|[Tt]hey)"

  defp slot_regex_fragment(:player_controlled_mass_subject, _slot_ctx),
    do: "(?:[Ll]ands|[Cc]reatures) target player controls"

  defp slot_regex_fragment(:possessive_anaphoric_subject, _slot_ctx), do: "(?:Its|its)"

  defp slot_regex_fragment(:permanent_subtype, _subs), do: "(?:Time Lord|[A-Z][A-Za-z'’-]*)"
  defp slot_regex_fragment(:planeswalker_subtype, _subs), do: "[A-Z][A-Za-z]*"
  defp slot_regex_fragment(:plural_subtype, _subs), do: "(?:Time Lords|[A-Z][A-Za-z'’-]*)"

  defp slot_regex_fragment(:spell_subtype, _subs) do
    "(?:" <> (Subtypes.all_spell_subtypes() |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp slot_regex_fragment(:copy_exceptions, _slot_ctx) do
    tp_no_pt_color =
      "(?:a|an) (?:" <> @tp_subtypes <> "(?: " <> @tp_card_types <> ")?|" <> @tp_card_types <> ")"

    kw_frag = "[a-z ,]+"
    quoted = ~S|"[^"\n]+"|

    "(?:it's " <>
      tp_no_pt_color <>
      " in addition to its other types and it has (?:" <>
      quoted <>
      "|" <>
      kw_frag <>
      ~S|\.)| <>
      "|it's " <>
      tp_no_pt_color <>
      ~S| in addition to its other (?:creature )?types\.| <>
      "|it's an? (?:artifact|enchantment|land|creature) and it has " <>
      quoted <>
      "|it has (?:" <>
      kw_frag <>
      " and " <>
      quoted <>
      "|" <>
      quoted <>
      "|" <>
      kw_frag <>
      ~S|\.)| <>
      ~S{|it's (?:0|[1-9][0-9]*)/(?:0|[1-9][0-9]*)\.)}
  end

  defp slot_regex_fragment(:prevention_damage_recipient, _subs) do
    "(?:you or a permanent you control|you or a creature you control|a planeswalker you control|equipped creature|an? (?:Time Lord|[A-Z][A-Za-z'’-]*) creature you control|you)"
  end

  defp slot_regex_fragment(:sentence_if_condition, _subs) do
    "If (?:you attacked this turn|a creature died this turn|a permanent left the battlefield under your control this turn|an opponent lost life this turn|you've gained (?:[a-z]+|[1-9][0-9]*) or more life this turn|there are (?:[a-z]+|[1-9][0-9]*) or more cards in your graveyard|there are (?:[a-z]+|[1-9][0-9]*) or more creatures on the battlefield|creatures you control have total power (?:[a-z]+|[1-9][0-9]*) or greater|you control (?:[a-z]+|[1-9][0-9]*) or more (?:creatures|lands|artifacts|enchantments|permanents)|you control (?:another|a) creature with power (?:[a-z]+|[1-9][0-9]*) or greater|you control (?:another|an|a) (?:artifact|creature|enchantment|land|planeswalker|permanent|Time Lord|[A-Z][A-Za-z'’-]*)|" <>
      hand_or_exile_condition_frag() <> ")"
  end

  defp slot_regex_fragment(:sacrifice_trigger_filter, _subs) do
    "(?:\\{SELF\\} or )?(?:another|an|a) (?:nontoken )?(?:noncreature )?(?:(?:white|blue|black|red|green) )?(?:artifact or creature|creature or artifact|Clue or Food|(?:Blood|Clue|Food|Treasure|Junk|Map|Powerstone|Shard|Gold) token|permanent|creature|artifact|enchantment|land|token|Time Lord|[A-Z][A-Za-z'’-]*)"
  end

  defp slot_regex_fragment(:sacrifice_plural_filter, _subs) do
    "(?:other )?(?:nontoken )?(?:Blood tokens|Clue tokens|Food tokens|Treasure tokens|permanents|creatures|artifacts|enchantments|lands|tokens|Clues|Foods|Treasures)"
  end

  defp slot_regex_fragment(:legendary_trigger_filter, _subs) do
    "(?:another|a) legendary (?:creature|permanent|Time Lord|[A-Z][A-Za-z'’-]*) you control"
  end

  defp slot_regex_fragment(:copy_permanent_filter, _subs) do
    "(?:a creature you control with power (?:[a-z]+|[1-9][0-9]*) or greater|an artifact or creature you control|any artifact or creature on the battlefield|any artifact or enchantment on the battlefield|any nonland permanent on the battlefield|a creature an opponent controls|a creature you control|an enchantment you control|any creature on the battlefield|any artifact on the battlefield|any enchantment on the battlefield|any land on the battlefield|any (?:Time Lord|[A-Z][A-Za-z'’-]*) creature on the battlefield|any (?:Time Lord|[A-Z][A-Za-z'’-]*) on the battlefield)"
  end

  defp slot_regex_fragment(:divide_targets, _subs) do
    "(?:any number of target creatures and/or planeswalkers|one, two, or three target creatures)"
  end

  defp slot_regex_fragment(:divide_creature_targets, _subs) do
    "one, two, or three target creatures"
  end

  defp slot_regex_fragment(:mana_restriction, _subs) do
    "(?:a creature spell|a spell with devoid|an? (?:Time Lord|[A-Z][A-Za-z'’-]*) creature spell|an? (?:Time Lord|[A-Z][A-Za-z'’-]*) spell)"
  end

  defp slot_regex_fragment(:landwalk_keyword, _subs) do
    "(?i:" <>
      (@landwalk_keyword_map
       |> Map.keys()
       |> Enum.sort_by(&(-String.length(&1)))
       |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp slot_regex_fragment(:cycling_mana_cost, _subs) do
    sym = "\\{(?:[WUBRGCS]|2/[WUBRG]|W/U|W/B|U/B|U/R|B/R|B/G|R/G|R/W|G/W|G/U)\\}"
    "(?:\\{0\\}|(?:\\{[1-9][0-9]*\\}|" <> sym <> ")(?:" <> sym <> ")*)"
  end

  defp slot_regex_fragment(:x_mana_cost, _subs) do
    sym = "\\{(?:[WUBRGCS]|2/[WUBRG]|W/U|W/B|U/B|U/R|B/R|B/G|R/G|R/W|G/W|G/U)\\}"
    "\\{X\\}(?:\\{X\\})*(?:\\{[1-9][0-9]*\\})?(?:" <> sym <> ")*"
  end

  defp slot_regex_fragment(:look_reveal_card_filter, _subs) do
    "(?:an instant or sorcery|an artifact|a creature or land|a creature|a permanent|a colorless|(?:a|an) (?:Time Lord|[A-Z][A-Za-z'’-]*) or land)"
  end

  defp slot_regex_fragment(:cycling_type, _subs) do
    "(?:Basic land|Time Lord|[A-Z][A-Za-z'’-]*)"
  end

  defp slot_regex_fragment(:gy_unearth_filter, _subs) do
    "(?:artifact creature|creature|artifact|nonland)"
  end

  defp slot_regex_fragment(:hand_cycling_card_filter, _subs) do
    @hand_cycling_card_filter_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:protection_quality_list, _subs) do
    protection_quality_list_regex_fragment()
  end

  defp slot_regex_fragment(:blocker_attacker_filter, _subs) do
    c = "(?:white|blue|black|red|green)"

    "(?:creatures with flying|creatures you control|creatures with power [1-9][0-9]* or (?:greater|less)|" <>
      c <>
      " creatures with power [1-9][0-9]* or greater|" <>
      c <>
      " creatures|artifact creatures|Time Lords|[A-Z][A-Za-z'’-]*)"
  end

  defp slot_regex_fragment(:next_spell_cascade_filter, _subs) do
    "(?:noncreature|creature)"
  end

  defp slot_regex_fragment(:choose_own_permanent, _subs) do
    c = "(?:white|blue|black|red|green)"

    mod =
      "(?:(?:" <>
        c <>
        " or " <>
        c <> "|non" <> c <> "|" <> c <> "|nonland|basic|nonbasic|legendary|untapped|tapped) )?"

    "(?i:(?:a|an|another) " <> mod <> "(?:land|creature|permanent|artifact|enchantment))"
  end

  defp slot_regex_fragment(:choose_hand_card, _subs) do
    c = "(?:white|blue|black|red|green)"

    mod =
      "(?:(?:" <> c <> " or " <> c <> "|non" <> c <> "|" <> c <> "|basic|legendary|artifact) )?"

    "(?i:(?:a|an) (?:" <>
      mod <>
      "(?:land|creature|artifact|enchantment|planeswalker|permanent)|(?:Time Lord|[A-Z][A-Za-z'’-]*) permanent) card)"
  end

  defp slot_regex_fragment(:choose_hand_cards_plural, _subs) do
    c = "(?:white|blue|black|red|green)"
    mod = "(?:(?:non" <> c <> "|" <> c <> "|basic|legendary|artifact) )?"
    "(?i:" <> mod <> "(?:land|creature|artifact|enchantment|planeswalker|permanent) cards)"
  end

  defp slot_regex_fragment(:combat_creature_filter, _subs) do
    c = "(?:white|blue|black|red|green)"

    "(?:a creature with flying|a non-[A-Z][A-Za-z'’-]* creature|a non" <>
      c <> " creature|a " <> c <> " or " <> c <> " creature|a creature)"
  end

  defp slot_regex_fragment(:delayed_dies_filter, _subs) do
    "(?i:a (?:nontoken )?creature(?: you control)?)"
  end

  defp slot_regex_fragment(:cast_spell_filter, _subs) do
    c = "(?:white|blue|black|red|green)"

    "(?:an Adventure instant or sorcery spell|an Adventure spell|a creature spell that has an Adventure|an instant or sorcery spell|an artifact spell|a noncreature or (?:Time Lord|[A-Z][A-Za-z'’-]*) spell|a " <>
      c <>
      " or " <>
      c <>
      " instant or sorcery spell|a " <>
      c <>
      " or " <>
      c <>
      " spell|a spell of the chosen color|a spell that targets \\{SELF\\}|a noncreature spell|a creature spell|a spell)"
  end

  defp slot_regex_fragment(:quoted_ability, _subs) do
    "[^\"\\n]+"
  end

  defp slot_regex_fragment(:card_filter, _subs) do
    "(?:basic (?:Plains|Island|Swamp|Mountain|Forest)|" <>
      (@card_filter_map
       |> Map.keys()
       |> Enum.reject(&String.starts_with?(&1, "basic "))
       |> then(&["basic land" | &1])
       |> Enum.sort_by(&(-String.length(&1)))
       |> Enum.map_join("|", &Regex.escape/1)) <> ")"
  end

  defp slot_regex_fragment(:hand_card_filter, _subs) do
    @hand_card_filter_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:subtype_list, _subs) do
    "(?:Time Lord|[A-Z][A-Za-z'’-]*)(?: (?:Time Lord|[A-Z][A-Za-z'’-]*))*"
  end

  defp slot_regex_fragment(:token_ability, _subs) do
    "[^\"\\n]+"
  end

  defp slot_regex_fragment(:station_body, _subs) do
    "[^\\n]+"
  end

  defp slot_regex_fragment(:hand_reveal_card, _subs) do
    basic = "(?:Plains|Island|Swamp|Mountain|Forest)"
    "(?:a|an) (?:" <> basic <> " or " <> basic <> "|Time Lord|[A-Z][A-Za-z'’-]*)"
  end

  defp slot_regex_fragment(:mass_singular_subject, slot_ctx) do
    subject_slot_regex(:mass_singular_subject, slot_ctx)
  end

  defp slot_regex_fragment(:mass_plural_subject, slot_ctx) do
    subject_slot_regex(:mass_plural_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_flashback_subject, slot_ctx) do
    subject_slot_regex(:gy_flashback_subject, slot_ctx)
  end

  defp slot_regex_fragment(:gy_mass_subject, slot_ctx) do
    subject_slot_regex(:gy_mass_subject, slot_ctx)
  end

  defp slot_regex_fragment(:search_card_filter, _subs) do
    "(?:an instant or sorcery card with mana value [1-9][0-9]*|a creature card with mana value [1-9][0-9]* or greater)"
  end

  defp slot_regex_fragment(:self_graveyard_redirect, _subs),
    do: ~S"(?:exile it|reveal \{SELF\} and shuffle it into its owner's library)"

  defp slot_regex_fragment(:activation_condition, _subs) do
    "(?:you attacked this turn|a creature died this turn" <>
      "|there are (?:[a-z]+|[1-9][0-9]*) or more cards in your graveyard" <>
      "|you control a creature with power [1-9][0-9]* or greater" <>
      "|creatures you control have total power (?:[a-z]+|[1-9][0-9]*) or greater" <>
      "|you control no (?:creatures|lands|artifacts|enchantments|permanents)" <>
      "|you control (?:[a-z]+|[1-9][0-9]*) or more (?:(?:white|blue|black|red|green) )?(?:creatures|lands|artifacts|enchantments|permanents)" <>
      "|you control an? (?:[A-Za-z'’-]+(?: [A-Za-z'’-]+)?)(?: or an? (?:[A-Za-z'’-]+(?: [A-Za-z'’-]+)?))?" <>
      "|you have at least (?:[a-z]+|[1-9][0-9]*) life more than your starting life total" <>
      "|\\{SELF\\}'s (?:power|toughness) is (?:[a-z]+|[1-9][0-9]*) or (?:greater|less)" <>
      "|there are (?:[a-z]+|[1-9][0-9]*) or more (?:" <>
      @counter_kind_frag <>
      ") counters on \\{SELF\\}" <>
      "|\\{SELF\\} has (?:[a-z]+|[1-9][0-9]*) or more (?:" <>
      @counter_kind_frag <>
      ") counters on it" <>
      "|enchanted (?:creature|permanent|land|artifact) is (?:untapped|tapped)" <>
      "|" <>
      hand_or_exile_condition_frag() <>
      "|" <> existential_player_condition_frag() <> ")"
  end

  defp slot_regex_fragment(:energy_amount, _subs) do
    "(?:(?:\\{E\\})+|(?:[a-z]+|[1-9][0-9]*) \\{E\\})"
  end

  defp slot_regex_fragment(:gy_encore_filter, _subs) do
    "(?:artifact creature|creature)"
  end

  defp slot_regex_fragment(:opponent_hand_condition, _subs) do
    "if that player has (?:no cards in hand|(?:[a-z]+|[1-9][0-9]*) or (?:fewer|more) cards in hand)"
  end

  defp slot_regex_fragment(:signed_x_pt_mod, _subs) do
    "(?:\\+X/\\+X|-X/-X|\\+X/-X|\\+X/\\+0|\\+0/\\+X|-X/-0|-0/-X)"
  end

  defp slot_regex_fragment(:unless_action, _subs) do
    literal =
      @unless_action_map
      |> Map.keys()
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map_join("|", &Regex.escape/1)

    "(?:" <>
      literal <>
      "|discards? (?:[a-z]+|[1-9][0-9]*) cards|sacrifices? (?:[a-z]+|[1-9][0-9]*) (?:creatures|nonland permanents) of their choice)"
  end

  defp slot_regex_fragment(:sentence_duration, _subs) do
    @sentence_duration_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
    |> then(&("(?:" <> &1 <> ")"))
  end

  defp slot_regex_fragment(:unless_condition, _subs) do
    static_alts =
      @unless_condition_map
      |> Map.keys()
      |> Enum.sort_by(&(-String.length(&1)))
      |> Enum.map_join("|", &Regex.escape/1)

    "(?:" <> static_alts <> "|(?:a player|an opponent) has (?:[a-z]+|[1-9][0-9]*) or less life)"
  end

  defp slot_regex_fragment(:sac_permanent_filter, _subs) do
    @sac_permanent_filter_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:dynamic_pt_mod, _subs) do
    @dynamic_pt_mod_map
    |> Map.keys()
    |> Enum.sort_by(&(-String.length(&1)))
    |> Enum.map_join("|", &Regex.escape/1)
  end

  defp slot_regex_fragment(:damageable_creature_subject, slot_ctx) do
    subject_slot_regex(:damageable_creature_subject, slot_ctx)
  end

  defp slot_regex_fragment(:creature_token_spec, _subs) do
    c = "(?:white|blue|black|red|green)"

    color_list =
      "(?:colorless|" <> c <> "(?:(?:, " <> c <> ")+, and " <> c <> "| and " <> c <> ")?)"

    "(?:0|[1-9][0-9]*)/(?:0|[1-9][0-9]*) " <>
      color_list <>
      " (?:(?:Time Lord|[A-Z][A-Za-z'’-]*)(?: (?:Time Lord|[A-Z][A-Za-z'’-]*))*)(?: (?:artifact|enchantment|land))*"
  end

  defp slot_regex_fragment(:keyword_list, slot_ctx) do
    kw_lookup = Map.delete(keyword_lookup_map(slot_ctx), "rebound")

    case Map.keys(kw_lookup) do
      [] ->
        "(?!x)x"

      keys ->
        plain_kw =
          "(?i:" <>
            (keys
             |> Enum.sort_by(&(-String.length(&1)))
             |> Enum.map_join("|", &Regex.escape/1)) <>
            ")"

        prot_kw =
          "(?i:protection from )(?!everything\\b)" <> protection_quality_list_regex_fragment()

        toxic_kw = "(?i:toxic [1-9][0-9]*)"

        kw = "(?:" <> prot_kw <> "|" <> toxic_kw <> "|" <> plain_kw <> ")"

        "(?:" <> kw <> "(?:(?:, " <> kw <> ")+, and " <> kw <> "| and " <> kw <> ")?)"
    end
  end

  defp hand_or_exile_condition_frag do
    "you have no cards in hand|an opponent has no cards in hand|you have a card in hand|you have (?:[a-z]+|[1-9][0-9]*) or (?:more|fewer) cards in hand|you have exactly (?:[a-z]+|[1-9][0-9]*) cards in (?:your )?hand|you own a card in exile|an opponent owns a card in exile"
  end

  defp protection_quality_list_regex_fragment do
    pq =
      "(?:each color|all colors|monocolored spells|multicolored spells|colorless spells|colored spells|instant and sorcery spells|(?:white|blue|black|red|green|instant|sorcery|artifact|creature|enchantment|planeswalker|noncreature) spells|artifact creatures|legendary creatures|snow permanents|white|blue|black|red|green|colorless|colored|monocolored|multicolored|instants|sorceries|artifacts|enchantments|creatures|planeswalkers|lands|battles|kindred|spells|tokens|Time Lords|[A-Z][A-Za-z'’-]*)"

    "(?:" <> pq <> "(?:(?:, from " <> pq <> ")+, and from " <> pq <> "| and from " <> pq <> ")?)"
  end

  # --- Slot context extraction and English list splitting ---

  defp keyword_lookup_map(slot_ctx) do
    {_subs, kw_map} = extract_slot_ctx(slot_ctx)

    if map_size(kw_map) > 0 do
      Map.new(kw_map, fn {k, %{atom: atom}} -> {k, atom} end)
    else
      @keyword_text_map
    end
  end

  defp extract_slot_ctx(%{subjects: subs, keywords: kws}) when is_map(subs) and is_map(kws) do
    {subs, kws}
  end

  defp extract_slot_ctx(%{subjects: subs}) when is_map(subs), do: {subs, %{}}

  defp extract_slot_ctx(%{keywords: kws}) when is_map(kws), do: {%{}, kws}

  defp extract_slot_ctx(subs) when is_map(subs), do: {subs, %{}}

  defp extract_subject_parts(%{subject_parts: sp}), do: sp
  defp extract_subject_parts(%{library: %{subject_parts: sp}}), do: sp
  defp extract_subject_parts(_), do: nil

  defp parse_color_list("colorless"), do: {:ok, []}

  defp parse_color_list(str) when is_binary(str) do
    with {:ok, parts} <- split_english_list(str),
         {:ok, colors} <- parse_color_tokens(parts) do
      validate_color_list(colors, str)
    else
      :error -> {:error, {:invalid_token_colors, str}}
      {:error, _} = err -> err
    end
  end

  defp parse_color_tokens(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn tok, {:ok, acc} ->
      case Map.fetch(@card_color_map, String.trim(tok)) do
        {:ok, color} -> {:cont, {:ok, acc ++ [color]}}
        :error -> {:halt, {:error, {:invalid_token_color, tok}}}
      end
    end)
  end

  defp validate_color_list([], str), do: {:error, {:empty_token_colors, str}}

  defp validate_color_list(colors, _str) do
    if length(Enum.uniq(colors)) == length(colors),
      do: {:ok, colors},
      else: {:error, {:duplicate_token_colors, colors}}
  end

  defp split_english_list(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    cond do
      trimmed == "" -> :error
      String.contains?(trimmed, ", ") -> split_comma_english_list(trimmed)
      String.contains?(trimmed, " and ") -> split_two_item_english_list(trimmed)
      true -> {:ok, [trimmed]}
    end
  end

  defp split_comma_english_list(trimmed) do
    parts = String.split(trimmed, ", ", trim: false)

    with true <- length(parts) >= 3,
         {init, [last]} = Enum.split(parts, length(parts) - 1),
         true <- String.starts_with?(last, "and "),
         false <- Enum.any?(init, &String.contains?(&1, " and ")) do
      {:ok, init ++ [String.replace_prefix(last, "and ", "")]}
    else
      _ -> :error
    end
  end

  defp split_two_item_english_list(trimmed) do
    case String.split(trimmed, " and ", trim: false) do
      [a, b] -> {:ok, [a, b]}
      _ -> :error
    end
  end

  # --- Subject-domain regexes and phrase matching ---

  defp subject_regex_union(entries, slot_ctx) do
    entries
    |> Enum.sort_by(fn e ->
      {-Map.get(e, :literal_len, String.length(e.pattern)), length(Map.get(e, :slots, [])), e.id}
    end)
    |> Enum.map_join("|", &subject_entry_regex(&1, slot_ctx))
  end

  defp subject_entry_regex(%{slots: [], pattern: pat}, _slot_ctx) do
    subject_pattern_regex(pat)
  end

  defp subject_entry_regex(%{pattern: pat}, slot_ctx) do
    parts = Regex.split(@placeholder_regex, pat, include_captures: true)

    {regex_parts, _seen?} =
      Enum.reduce(parts, {[], false}, &compile_subject_entry_part(&1, &2, slot_ctx))

    Enum.join(regex_parts, "")
  end

  defp compile_subject_entry_part("", acc_state, _slot_ctx), do: acc_state

  defp compile_subject_entry_part(part, {acc, seen?}, slot_ctx) do
    case Regex.run(~r/^\{([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)\}$/, part) do
      [_, _name, type_str] ->
        type_atom = Map.fetch!(@slot_type_by_str, type_str)
        frag = slot_regex_fragment(type_atom, slot_ctx)
        {acc ++ ["(?:" <> frag <> ")"], true}

      nil ->
        escaped = escape_pattern_literal(part, not seen?)
        {acc ++ [escaped], true}
    end
  end

  defp subject_pattern_regex(pat) do
    case String.next_grapheme(pat) do
      {first, rest} ->
        up = String.upcase(first)
        down = String.downcase(first)

        if up != down do
          "[" <> Regex.escape(up) <> Regex.escape(down) <> "]" <> Regex.escape(rest)
        else
          Regex.escape(pat)
        end

      nil ->
        ""
    end
  end

  # Identifies ambiguity errors from subject or recursive-ability decoding so
  # `Preme.Templates.Matcher` surfaces them rather than treating them as non-matches.
  @doc false
  @spec ambiguity_error?(term()) :: boolean()
  def ambiguity_error?({tag, _, _})
      when tag in [
             :ambiguous_subject,
             :ambiguous_quoted_ability,
             :ambiguous_granted_ability,
             :ambiguous_token_ability,
             :ambiguous_delayed_body,
             :ambiguous_reflexive_body
           ],
      do: true

  def ambiguity_error?(_), do: false

  # Flat-entry-only subject phrase check against a single subject list without grammar lookup.
  @doc false
  @spec check_subject_phrase(String.t(), [map()], map()) :: {:ok, term()} | {:error, term()}
  def check_subject_phrase(raw, entries, slot_ctx) when is_binary(raw) and is_list(entries) do
    match_subject_domain(raw, entries, slot_ctx)
  end

  # Used by `Preme.Templates.Checker` to detect ambiguous overlap between flat subject
  # entries and `Preme.Templates.SubjectGrammar` rules within a single domain.
  @doc false
  @spec check_subject_phrase_for_domain(atom(), String.t(), [map()], map()) ::
          {:ok, term()} | {:error, term()}
  def check_subject_phrase_for_domain(domain, raw, entries, slot_ctx)
      when is_atom(domain) and is_binary(raw) and is_list(entries) do
    trimmed = String.trim(raw)

    flat_matches =
      entries
      |> Enum.sort_by(fn e ->
        {-Map.get(e, :literal_len, String.length(e.pattern)), length(Map.get(e, :slots, [])),
         e.id}
      end)
      |> Enum.flat_map(&match_subject_entry(&1, trimmed, slot_ctx))

    grammar_matches = match_grammar_phrase_for_domain(domain, trimmed, slot_ctx)

    case flat_matches ++ grammar_matches do
      [] -> {:error, {:unmatched_subject, raw}}
      [{_id, ir}] -> {:ok, ir}
      many -> {:error, {:ambiguous_subject, raw, collect_ambiguous_subject_ids(many)}}
    end
  end

  defp match_grammar_phrase_for_domain(domain, trimmed, slot_ctx) do
    case extract_subject_parts(slot_ctx) do
      nil ->
        []

      sp ->
        case SubjectGrammar.parse_for_domain(domain, trimmed, sp) do
          {:ok, ir, %{subject_ids: ids}} -> [{ids, ir}]
          {:error, _} -> []
        end
    end
  end

  defp collect_ambiguous_subject_ids(many) do
    many
    |> Enum.flat_map(fn
      {list, _ir} when is_list(list) -> list
      {id, _ir} -> [id]
    end)
    |> Enum.uniq()
  end

  # Builds a word-boundary scan regex for a single subject entry so
  # `Preme.Templates.Checker` can locate subject phrases hardcoded inside patterns.
  @doc false
  @spec subject_scan_regex(map(), map()) :: Regex.t()
  def subject_scan_regex(entry, slot_ctx) when is_map(entry) do
    body = subject_entry_regex(entry, slot_ctx)
    Regex.compile!("(?<![A-Za-z0-9])(" <> body <> ")(?![A-Za-z0-9])", "u")
  end

  # Instantiates a subject entry's inner slot placeholders with concrete English
  # sample tokens for `Preme.Templates.Loader` and `Preme.Templates.Checker` overlap checks.
  @doc false
  @spec sample_subject_phrase(map()) :: String.t()
  def sample_subject_phrase(%{slots: [], pattern: pat}), do: pat

  def sample_subject_phrase(%{pattern: pat}) do
    Regex.replace(@placeholder_regex, pat, fn match ->
      case Regex.run(~r/^\{([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)\}$/, match) do
        [_, _name, type_str] -> sample_phrase_for_subject_slot(type_str)
        _ -> match
      end
    end)
  end

  defp sample_phrase_for_subject_slot("pos_number"), do: "2"
  defp sample_phrase_for_subject_slot("plural_number"), do: "two"
  defp sample_phrase_for_subject_slot("number"), do: "2"
  defp sample_phrase_for_subject_slot("creature_type"), do: "Elf"
  defp sample_phrase_for_subject_slot("plural_subtype"), do: "Elves"
  defp sample_phrase_for_subject_slot("spell_subtype"), do: "Arcane"
  defp sample_phrase_for_subject_slot("permanent_subtype"), do: "Equipment"
  defp sample_phrase_for_subject_slot("color"), do: "white"
  defp sample_phrase_for_subject_slot("counter_kind"), do: "+1/+1"
  defp sample_phrase_for_subject_slot("keyword"), do: "flying"
  defp sample_phrase_for_subject_slot("basic_land_type"), do: "Plains"
  defp sample_phrase_for_subject_slot(_other), do: "Elf"

  defp match_subject_domain(raw, entries, slot_ctx) do
    trimmed = String.trim(raw)

    matches =
      entries
      |> Enum.sort_by(fn e ->
        {-Map.get(e, :literal_len, String.length(e.pattern)), length(Map.get(e, :slots, [])),
         e.id}
      end)
      |> Enum.flat_map(&match_subject_entry(&1, trimmed, slot_ctx))

    case matches do
      [] -> {:error, {:unmatched_subject, raw}}
      [{_id, ir}] -> {:ok, ir}
      many -> {:error, {:ambiguous_subject, raw, Enum.map(many, &elem(&1, 0))}}
    end
  end

  defp quoted_ability_matches(library, trimmed) do
    norm_ab = %NormalizedAbility{line: 1, raw: trimmed, text: trimmed, bullets: nil}

    library
    |> Matcher.all_matches(norm_ab, spell_card?: false, forbid_self_other?: true)
    |> Enum.filter(fn {ab, _} -> valid_emblem_ability?(ab) end)
  end

  defp match_subject_entry(entry, trimmed, slot_ctx) do
    for {id, ir, _} <- subject_matches(entry, trimmed, slot_ctx, &parse_subject_slots/3),
        do: {id, ir}
  end

  defp match_subject_entry_with_trace(entry, trimmed, slot_ctx) do
    for {id, ir, trace} <-
          subject_matches(entry, trimmed, slot_ctx, &parse_subject_slots_with_trace/3),
        do: {:flat, id, ir, trace || empty_trace()}
  end

  defp subject_matches(entry, trimmed, slot_ctx, parser) do
    case Map.get(entry, :slots, []) do
      [] ->
        for {id, ir} <- match_literal_subject_entry(entry, trimmed), do: {id, ir, nil}

      slots ->
        with captures when is_list(captures) <-
               Regex.run(entry.compiled.regex, trimmed, capture: :all_but_first),
             {:ok, bindings, trace} <- parser.(slots, captures, slot_ctx),
             {:ok, instantiated} <- Instantiator.instantiate(entry.ir, bindings) do
          [{entry.id, instantiated, trace}]
        else
          _ -> []
        end
    end
  end

  defp match_literal_subject_entry(entry, trimmed) do
    if literal_subject?(entry.pattern, trimmed), do: [{entry.id, entry.ir}], else: []
  end

  # The text is the pattern, whose first letter may be in either case.
  defp literal_subject?(pattern, text) do
    case String.next_grapheme(pattern) do
      {first, rest} -> text in [String.upcase(first) <> rest, String.downcase(first) <> rest]
      nil -> text == ""
    end
  end

  defp parse_subject_slots(slots, captures, slot_ctx) do
    with {:ok, values} <- subject_bindings(slots, captures, slot_ctx), do: {:ok, values, nil}
  end

  defp subject_bindings(slots, captures, slot_ctx) do
    Enum.zip(slots, captures)
    |> Enum.reduce_while({:ok, %{}}, fn {{name, type}, cap}, {:ok, acc} ->
      case parse_value(type, cap, slot_ctx) do
        {:ok, val} -> {:cont, {:ok, Map.put(acc, name, val)}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp stamp_command_source_zones(%{kind: :static_group, statics: statics} = ab) do
    %{ab | statics: Enum.map(statics, &Map.put(&1, :source_zones, [:command]))}
  end

  defp stamp_command_source_zones(ab) when is_map(ab) do
    Map.put(ab, :source_zones, [:command])
  end

  # --- Activated and ward cost element decoders ---

  defp parse_cost_element("{T}"), do: {:ok, :tap}
  defp parse_cost_element("Tap {GRANTOR}"), do: {:ok, {:tap_object, :grantor}}
  defp parse_cost_element("Sacrifice {SELF}"), do: {:ok, {:sacrifice, :self}}
  defp parse_cost_element("Exile {SELF}"), do: {:ok, {:exile, :self}}

  defp parse_cost_element("Exile {SELF} from your graveyard"),
    do: {:ok, {:exile_from_graveyard, :self}}

  defp parse_cost_element("Discard {SELF}"), do: {:ok, {:discard, :self}}
  defp parse_cost_element("Discard your hand"), do: {:ok, :discard_hand}

  defp parse_cost_element("Return {SELF} to its owner's hand"),
    do: {:ok, {:return_to_hand, :self}}

  defp parse_cost_element("Sacrifice another creature") do
    {:ok, {:sacrifice, {:and, [:permanent, {:type, :creature}, :other, {:controller, :you}]}, 1}}
  end

  defp parse_cost_element("Sacrifice a creature") do
    {:ok, {:sacrifice, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}, 1}}
  end

  defp parse_cost_element("Sacrifice {SELF} and " <> rest) do
    with {:ok, {:sacrifice, pred, count}} <-
           parse_sacrifice_cost_phrase(rest, "Sacrifice {SELF} and " <> rest) do
      {:ok, [{:sacrifice, :self}, {:sacrifice, pred, count}]}
    end
  end

  defp parse_cost_element("Discard " <> phrase = seg) do
    parse_discard_cost_phrase(phrase, seg)
  end

  defp parse_cost_element("Reveal " <> rest = seg) do
    case Regex.run(~r/\A(?:a|an) (white|blue|black|red|green) card (?:in|from) your hand\z/, rest) do
      [_, c_str] ->
        with {:ok, color} <- parse_value(:color, c_str, %{}) do
          {:ok, {:reveal_from_hand, {:and, [:card, {:color, color}]}, 1}}
        end

      _ ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_cost_element("Return " <> rest = seg) do
    cond do
      match = Regex.run(~r/\A(a|an|one|1) (.+) you control to its owner's hand\z/u, rest) ->
        [_, _art, desc] = match

        with {:ok, body_preds} <- parse_cost_singular_descriptor(desc, seg) do
          {:ok, {:return_to_hand, wrap_controlled_permanent(body_preds), 1}}
        end

      match =
          Regex.run(~r/\A([a-z]+|[1-9][0-9]*) (.+) you control to their owner's hand\z/u, rest) ->
        [_, n_raw, desc] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}),
             {:ok, body_preds} <- parse_cost_plural_descriptor(desc, seg) do
          {:ok, {:return_to_hand, wrap_controlled_permanent(body_preds), n}}
        end

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_cost_element("Pay " <> rest = seg) do
    case Regex.run(~r/\A([1-9][0-9]*) life\z/, rest) do
      [_, n_str] ->
        {:ok, {:pay_life, String.to_integer(n_str)}}

      _ ->
        case parse_value(:energy_amount, rest, %{}) do
          {:ok, n} -> {:ok, {:pay_energy, n}}
          _ -> {:error, {:unknown_cost_element, seg}}
        end
    end
  end

  defp parse_cost_element(seg) do
    cond do
      Regex.match?(~r/\A(?:\{[0-9WUBRGCSX\/]+\})+\z/, seg) ->
        with {:ok, cost} <- parse_cost_mana_allow_x(seg) do
          {:ok, {:mana, cost}}
        end

      match =
          Regex.run(
            Regex.compile!(
              "\\APut (a|an|one|1) (" <> @counter_kind_frag <> ") counter on \\{SELF\\}\\z"
            ),
            seg
          ) ->
        [_, _one, kind_raw] = match

        with {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
          {:ok, {:add_counters, :self, kind, 1}}
        end

      match =
          Regex.run(
            Regex.compile!(
              "\\ARemove (a|an|one|1) (" <> @counter_kind_frag <> ") counter from \\{SELF\\}\\z"
            ),
            seg
          ) ->
        [_, _one, kind_raw] = match

        with {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
          {:ok, {:remove_counters, :self, kind, 1}}
        end

      match =
          Regex.run(
            Regex.compile!(
              "\\ARemove ([a-z]+|[1-9][0-9]*) (" <>
                  @counter_kind_frag <> ") counters from \\{SELF\\}\\z"
            ),
            seg
          ) ->
        [_, n_raw, kind_raw] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}),
             {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
          {:ok, {:remove_counters, :self, kind, n}}
        end

      match = Regex.run(~r/\ASacrifice (.+)\z/u, seg) ->
        [_, phrase] = match
        parse_sacrifice_cost_phrase(phrase, seg)

      match = Regex.run(~r/\ATap (.+) you control\z/u, seg) ->
        [_, phrase] = match
        parse_tap_objects_cost_phrase(phrase, seg)

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_cost_mana_allow_x(raw) do
    parse_canonical_mana_cost(raw, @canonical_mana_cost_x_re)
  end

  defp parse_ward_cost_element(seg) do
    cond do
      Regex.match?(~r/\A(?:\{[0-9WUBRGCS\/]+\})+\z/, seg) ->
        with {:ok, cost} <- parse_value(:mana_cost, seg, %{}) do
          {:ok, {:mana, cost}}
        end

      match = Regex.run(~r/\APay ([1-9][0-9]*) life\z/, seg) ->
        [_, n_str] = match
        {:ok, {:pay_life, String.to_integer(n_str)}}

      true ->
        {:error, {:unsupported_ward_cost_element, seg}}
    end
  end

  # --- Creature token specs and activation/existential conditions ---

  @token_extra_card_types %{
    "artifact" => :artifact,
    "enchantment" => :enchantment,
    "land" => :land
  }

  defp build_creature_token_spec(p_str, t_str, color_str, sub_str, extra_str, raw) do
    with {:ok, colors} <- parse_color_list(color_str),
         {:ok, extra_types} <- parse_token_extra_types(extra_str, raw),
         types = extra_types ++ [:creature],
         {:ok, subtypes} <- parse_token_subtypes_for_types(sub_str, types, raw) do
      {:ok,
       %{
         power: String.to_integer(p_str),
         toughness: String.to_integer(t_str),
         colors: colors,
         types: types,
         subtypes: subtypes
       }}
    end
  end

  defp parse_token_extra_types("", _raw), do: {:ok, []}

  defp parse_token_extra_types(extra_str, raw) do
    extra_str
    |> String.split(" ", trim: true)
    |> Enum.reduce_while({:ok, []}, fn w, {:ok, acc} ->
      append_token_extra_type(w, acc, raw)
    end)
  end

  defp append_token_extra_type(w, acc, raw) do
    case Map.fetch(@token_extra_card_types, w) do
      {:ok, t} ->
        if t in acc,
          do: {:halt, {:error, {:duplicate_token_type, w, raw}}},
          else: {:cont, {:ok, acc ++ [t]}}

      :error ->
        {:halt, {:error, {:invalid_token_extra_type, w, raw}}}
    end
  end

  defp parse_token_subtypes_for_types(sub_str, types, raw) do
    tokens =
      sub_str
      |> String.replace("’", "'")
      |> String.split(" ", trim: true)
      |> merge_time_lord_tokens()

    cond do
      tokens == [] ->
        {:error, {:empty_token_subtypes, raw}}

      length(Enum.uniq(tokens)) != length(tokens) ->
        {:error, {:duplicate_token_subtypes, raw}}

      Enum.all?(tokens, fn s ->
        Subtypes.permanent_subtype?(s) and Subtypes.correlated?(Subtypes.set_of(s), types)
      end) ->
        {:ok, tokens}

      true ->
        {:error, {:invalid_token_subtypes, sub_str, types, raw}}
    end
  end

  defp merge_time_lord_tokens(["Time", "Lord" | rest]),
    do: ["Time Lord" | merge_time_lord_tokens(rest)]

  defp merge_time_lord_tokens([h | t]), do: [h | merge_time_lord_tokens(t)]
  defp merge_time_lord_tokens([]), do: []

  # Shares condition expressions with intervening-if triggers (CR 603.4). Activated
  # ability restrictions (CR 602.5b) are checked at activation time before cost payment,
  # never re-checked on resolution.
  defp parse_activation_condition(condition, raw)
       when condition in ["you attacked this turn", "a creature died this turn"],
       do: parse_if_condition("if " <> condition, raw)

  defp parse_activation_condition("you control a creature with power " <> _ = text, raw),
    do: parse_if_creature_power("if " <> text) || {:error, {:invalid_activation_condition, raw}}

  defp parse_activation_condition(trimmed, raw) do
    with nil <- parse_if_graveyard_count("if " <> trimmed),
         :nomatch <- try_ac_control_conditions(trimmed, raw),
         :nomatch <- try_ac_life_or_self_conditions(trimmed),
         nil <- parse_hand_or_exile_condition(trimmed),
         nil <- parse_existential_player_condition(trimmed) do
      {:error, {:invalid_activation_condition, raw}}
    end
  end

  defp existential_player_condition_frag(opts \\ []) do
    num = "(?:[a-z]+|[1-9][0-9]*)"

    color_alt =
      if Keyword.get(opts, :include_opponent_color?, true) do
        "|an opponent controls a (?:white|blue|black|red|green|multicolored) permanent"
      else
        "|an opponent controls a multicolored permanent"
      end

    "(?:a player|an opponent) has " <>
      num <>
      " or less life" <>
      "|a player has no cards in hand" <>
      "|an opponent has " <>
      num <>
      " or more cards in their graveyard" <>
      "|an opponent has " <>
      num <>
      " or more poison counters" <>
      "|an opponent is poisoned" <>
      "|an opponent controls " <>
      num <>
      " or more (?:creatures|lands|artifacts|enchantments|permanents)" <>
      color_alt <>
      "|an opponent controls more (?:lands|creatures) than you" <>
      "|an opponent has more (?:life|cards in hand) than you" <>
      "|an opponent discarded a card this turn" <>
      "|an opponent lost life this turn" <>
      "|an opponent was dealt damage this turn"
  end

  defp parse_existential_life_condition(rest) do
    case Regex.run(~r/\A(a player|an opponent) has ([a-z]+|[1-9][0-9]*) or less life\z/, rest) do
      [_, scope_str, n_raw] ->
        scope = if scope_str == "a player", do: :any_player, else: :opponent

        case parse_value(:pos_number, n_raw, %{}) do
          {:ok, n} -> {:ok, {:any_player_satisfies, scope, {:life_cmp, :lte, n}}}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Excludes `"an opponent controls a {color} permanent"` so static-condition templates
  # do not overlap ambiguously with the dedicated opponent-colored-permanent static template.
  defp parse_static_existential_player_condition(rest) do
    if Regex.match?(~r/\Aan opponent controls a (?:white|blue|black|red|green) permanent\z/, rest) do
      nil
    else
      parse_existential_player_condition(rest)
    end
  end

  defp parse_existential_player_condition("a player has no cards in hand"),
    do: {:ok, {:any_player_satisfies, :any_player, {:zone_count_cmp, :hand, :eq, 0}}}

  defp parse_existential_player_condition("an opponent is poisoned"),
    do: {:ok, {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, 1}}}

  defp parse_existential_player_condition("an opponent discarded a card this turn"),
    do: {:ok, {:any_player_satisfies, :opponent, :discarded_card_this_turn}}

  defp parse_existential_player_condition("an opponent lost life this turn"),
    do: {:ok, {:lost_life_this_turn, :each_opponent}}

  defp parse_existential_player_condition("an opponent was dealt damage this turn"),
    do: {:ok, {:any_player_satisfies, :opponent, :dealt_damage_this_turn}}

  defp parse_existential_player_condition("an opponent has more life than you"),
    do: {:ok, {:any_player_satisfies, :opponent, :more_life_than_controller}}

  defp parse_existential_player_condition("an opponent has more cards in hand than you"),
    do: {:ok, {:any_player_satisfies, :opponent, :more_cards_in_hand_than_controller}}

  defp parse_existential_player_condition("an opponent controls more lands than you"),
    do:
      {:ok,
       {:any_player_satisfies, :opponent,
        {:controls_more_than_controller, {:and, [:permanent, {:type, :land}]}}}}

  defp parse_existential_player_condition("an opponent controls more creatures than you"),
    do:
      {:ok,
       {:any_player_satisfies, :opponent,
        {:controls_more_than_controller, {:and, [:permanent, {:type, :creature}]}}}}

  defp parse_existential_player_condition("an opponent controls a multicolored permanent"),
    do:
      {:ok,
       {:any_player_satisfies, :opponent,
        {:controls_count_cmp, {:and, [:permanent, @multicolored_pred]}, :gte, 1}}}

  defp parse_existential_player_condition(rest) do
    Enum.find_value(
      [
        &parse_existential_life_condition/1,
        &parse_existential_gy_count_condition/1,
        &parse_existential_poison_count_condition/1,
        &parse_existential_controls_count_condition/1,
        &parse_existential_controls_color_condition/1
      ],
      & &1.(rest)
    )
  end

  defp parse_existential_gy_count_condition(rest) do
    with [_, n_raw] <-
           Regex.run(
             ~r/\Aan opponent has ([a-z]+|[1-9][0-9]*) or more cards in their graveyard\z/,
             rest
           ),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      {:ok, {:any_player_satisfies, :opponent, {:zone_count_cmp, :graveyard, :gte, n}}}
    else
      _ -> nil
    end
  end

  defp parse_existential_poison_count_condition(rest) do
    with [_, n_raw] <-
           Regex.run(~r/\Aan opponent has ([a-z]+|[1-9][0-9]*) or more poison counters\z/, rest),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      {:ok, {:any_player_satisfies, :opponent, {:player_counter_cmp, "poison", :gte, n}}}
    else
      _ -> nil
    end
  end

  defp parse_existential_controls_count_condition(rest) do
    with [_, n_raw, noun] <-
           Regex.run(
             ~r/\Aan opponent controls ([a-z]+|[1-9][0-9]*) or more (creatures|lands|artifacts|enchantments|permanents)\z/,
             rest
           ),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      pred = Map.fetch!(@plural_perm_noun_map, noun)
      {:ok, {:any_player_satisfies, :opponent, {:controls_count_cmp, pred, :gte, n}}}
    else
      _ -> nil
    end
  end

  defp parse_existential_controls_color_condition(rest) do
    case Regex.run(~r/\Aan opponent controls a (white|blue|black|red|green) permanent\z/, rest) do
      [_, color_str] ->
        color = Map.fetch!(@card_color_map, color_str)

        {:ok,
         {:any_player_satisfies, :opponent,
          {:controls_count_cmp, {:and, [:permanent, {:color, color}]}, :gte, 1}}}

      _ ->
        nil
    end
  end

  defp try_ac_control_conditions(trimmed, raw) do
    cond do
      match =
          Regex.run(
            ~r/^creatures you control have total power ([a-z]+|[1-9][0-9]*) or greater$/,
            trimmed
          ) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok,
           {:cmp, :gte,
            {:sum_stat, :power,
             {:objects_in, :battlefield,
              {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, n}}
        end

      match =
          Regex.run(
            ~r/^you control no (creatures|lands|artifacts|enchantments|permanents)$/,
            trimmed
          ) ->
        [_, noun] = match
        pred = append_controller_you(Map.fetch!(@plural_perm_noun_map, noun))
        {:ok, {:not, {:exists, {:objects_in, :battlefield, pred}}}}

      match =
          Regex.run(
            ~r/^you control ([a-z]+|[1-9][0-9]*) or more (?:(white|blue|black|red|green) )?(creatures|lands|artifacts|enchantments|permanents)$/,
            trimmed
          ) ->
        [_, n_raw, color_str, noun] = match
        parse_ac_control_count(n_raw, color_str, noun)

      match =
          Regex.run(
            ~r/^you control an? ([A-Za-z'’-]+(?: [A-Za-z'’-]+)?)(?: or an? ([A-Za-z'’-]+(?: [A-Za-z'’-]+)?))?$/u,
            trimmed
          ) ->
        parse_ac_control_perm(match, raw)

      true ->
        :nomatch
    end
  end

  defp try_ac_life_or_self_conditions(trimmed) do
    cond do
      match =
          Regex.run(
            ~r/^you have at least ([a-z]+|[1-9][0-9]*) life more than your starting life total$/,
            trimmed
          ) ->
        parse_ac_life_above_starting(match)

      match =
          Regex.run(
            ~r/^\{SELF\}'s (power|toughness) is ([a-z]+|[1-9][0-9]*) or (greater|less)$/,
            trimmed
          ) ->
        [_, stat_str, n_raw, dir] = match
        parse_ac_self_stat(stat_str, n_raw, dir)

      match = Regex.run(ac_self_counters_regex(), trimmed) ->
        parse_ac_self_counters(match)

      match =
          Regex.run(
            ~r/^enchanted (creature|permanent|land|artifact) is (untapped|tapped)$/,
            trimmed
          ) ->
        [_, _noun, state_str] = match
        pred = if state_str == "tapped", do: :tapped, else: {:not, :tapped}
        {:ok, {:matches, :enchanted_object, pred}}

      true ->
        :nomatch
    end
  end

  defp ac_self_counters_regex do
    Regex.compile!(
      "^(?:there are ([a-z]+|[1-9][0-9]*) or more (" <>
        @counter_kind_frag <>
        ") counters on \\{SELF\\}|\\{SELF\\} has ([a-z]+|[1-9][0-9]*) or more (" <>
        @counter_kind_frag <> ") counters on it)$"
    )
  end

  defp parse_ac_life_above_starting([_, n_raw]) do
    with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      {:ok, {:cmp, :gte, {:life_total, :controller}, {:add, {:starting_life, :controller}, n}}}
    end
  end

  defp parse_ac_control_count(n_raw, color_str, noun) do
    with {:ok, n} <- parse_value(:pos_number, n_raw, %{}),
         {:ok, with_color} <-
           apply_optional_color_pred(Map.fetch!(@plural_perm_noun_map, noun), color_str) do
      pred = append_controller_you(with_color)
      {:ok, {:cmp, :gte, {:count, {:objects_in, :battlefield, pred}}, n}}
    end
  end

  defp apply_optional_color_pred(base_pred, ""), do: {:ok, base_pred}

  defp apply_optional_color_pred(base_pred, color_str) do
    with {:ok, c} <- parse_value(:color, color_str, %{}) do
      {:ok, append_pred_conjunct(base_pred, {:color, c})}
    end
  end

  defp parse_ac_self_stat(stat_str, n_raw, dir) do
    stat = if stat_str == "power", do: :power, else: :toughness
    cmp = if dir == "greater", do: :gte, else: :lte

    with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      {:ok, {:cmp, cmp, {:object_stat, stat, :self}, n}}
    end
  end

  defp parse_ac_self_counters([_, n1, k1]) do
    parse_ac_self_counters_pair(n1, k1)
  end

  defp parse_ac_self_counters([_, "", "", n2, k2]) do
    parse_ac_self_counters_pair(n2, k2)
  end

  defp parse_ac_self_counters_pair(n_raw, kind_raw) do
    with {:ok, n} <- parse_value(:pos_number, n_raw, %{}),
         {:ok, kind} <- parse_value(:counter_kind, kind_raw, %{}) do
      {:ok, {:cmp, :gte, {:object_stat, {:counters, kind}, :self}, n}}
    end
  end

  defp parse_ac_control_perm([_, p1], raw) do
    with {:ok, pred} <- parse_control_perm_descriptor(p1, raw) do
      {:ok, {:exists, {:objects_in, :battlefield, append_controller_you(pred)}}}
    end
  end

  defp parse_ac_control_perm([_, p1, p2], raw) do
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

  defp parse_control_perm_descriptor(desc, raw) do
    case Map.fetch(@singular_perm_type_map, desc) do
      {:ok, pred} ->
        {:ok, pred}

      :error ->
        parse_subtype_perm_descriptor(desc, raw)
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

  defp append_pred_conjunct({:and, list}, extra), do: {:and, list ++ [extra]}
  defp append_pred_conjunct(single, extra), do: {:and, [single, extra]}

  defp parse_unless_action(trimmed, raw) do
    case Map.fetch(@unless_action_map, trimmed) do
      {:ok, val} -> {:ok, val}
      :error -> parse_unless_dynamic_action(trimmed, raw)
    end
  end

  defp parse_unless_dynamic_action(trimmed, raw) do
    cond do
      match = Regex.run(~r/\Adiscards? ([a-z]+|[1-9][0-9]*) cards\z/, trimmed) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
          {:ok, %{option: :discard, kind: :discard, filter: :card, count: n}}
        end

      match =
          Regex.run(
            ~r/\Asacrifices? ([a-z]+|[1-9][0-9]*) (creatures|nonland permanents) of their choice\z/,
            trimmed
          ) ->
        parse_unless_sacrifice_plural(match)

      true ->
        {:error, {:invalid_unless_action, raw}}
    end
  end

  defp parse_unless_sacrifice_plural([_, n_raw, noun]) do
    filter =
      if noun == "creatures",
        do: {:and, [:permanent, {:type, :creature}]},
        else: :nonland_permanent

    with {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
      {:ok, %{option: :sacrifice, kind: :sacrifice, filter: filter, count: n}}
    end
  end

  # --- Discard, sacrifice, and tap cost phrase decoders ---

  defp parse_discard_cost_phrase(phrase, seg) do
    trimmed = String.trim(phrase)

    {tag, body} =
      if String.ends_with?(trimmed, " at random") do
        {:discard_random, String.replace_suffix(trimmed, " at random", "")}
      else
        {:discard, trimmed}
      end

    cond do
      body in ["a card", "one card", "1 card"] ->
        {:ok, {tag, :card, 1}}

      body == "another card" ->
        {:ok, {tag, {:and, [:card, :other]}, 1}}

      match = Regex.run(~r/\A(a|an|another|one|1) (.+) card\z/u, body) ->
        [_, art, desc] = match
        parse_discard_filtered(tag, 1, art == "another", desc, seg)

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) other cards\z/u, body) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
          {:ok, {tag, {:and, [:card, :other]}, n}}
        end

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) cards\z/u, body) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
          {:ok, {tag, :card, n}}
        end

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) (other )?(.+) cards\z/u, body) ->
        [_, n_raw, other_str, desc] = match

        with {:ok, n} <- parse_value(:plural_number, n_raw, %{}) do
          parse_discard_filtered(tag, n, other_str != "", desc, seg)
        end

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_discard_filtered(tag, count, other?, desc, seg) do
    case parse_discard_card_filter(String.trim(desc)) do
      {:ok, preds} ->
        all_preds = [:card | preds] ++ if(other?, do: [:other], else: [])
        {:ok, {tag, {:and, all_preds}, count}}

      :error ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_discard_card_filter("basic land"),
    do: {:ok, [{:supertype, :basic}, {:type, :land}]}

  defp parse_discard_card_filter("nonland"), do: {:ok, [{:not, {:type, :land}}]}
  defp parse_discard_card_filter("noncreature"), do: {:ok, [{:not, {:type, :creature}}]}

  defp parse_discard_card_filter("permanent") do
    {:ok,
     [
       {:or,
        [
          {:type, :artifact},
          {:type, :battle},
          {:type, :creature},
          {:type, :enchantment},
          {:type, :land},
          {:type, :planeswalker}
        ]}
     ]}
  end

  defp parse_discard_card_filter("instant or sorcery"),
    do: {:ok, [{:or, [{:type, :instant}, {:type, :sorcery}]}]}

  defp parse_discard_card_filter("creature or land"),
    do: {:ok, [{:or, [{:type, :creature}, {:type, :land}]}]}

  defp parse_discard_card_filter("artifact or creature"),
    do: {:ok, [{:or, [{:type, :artifact}, {:type, :creature}]}]}

  defp parse_discard_card_filter("artifact or enchantment"),
    do: {:ok, [{:or, [{:type, :artifact}, {:type, :enchantment}]}]}

  defp parse_discard_card_filter(desc) do
    cond do
      Map.has_key?(@card_color_map, desc) ->
        {:ok, [{:color, Map.fetch!(@card_color_map, desc)}]}

      match = Regex.run(~r/\A(white|blue|black|red|green) (.+)\z/u, desc) ->
        [_, color_str, rest] = match

        case parse_discard_noncolor_filter(rest) do
          {:ok, rest_preds} ->
            {:ok, [{:color, Map.fetch!(@card_color_map, color_str)} | rest_preds]}

          :error ->
            :error
        end

      true ->
        parse_discard_noncolor_filter(desc)
    end
  end

  defp parse_discard_noncolor_filter("nonland"), do: {:ok, [{:not, {:type, :land}}]}
  defp parse_discard_noncolor_filter("noncreature"), do: {:ok, [{:not, {:type, :creature}}]}

  defp parse_discard_noncolor_filter("instant or sorcery"),
    do: {:ok, [{:or, [{:type, :instant}, {:type, :sorcery}]}]}

  defp parse_discard_noncolor_filter("creature or land"),
    do: {:ok, [{:or, [{:type, :creature}, {:type, :land}]}]}

  defp parse_discard_noncolor_filter("artifact or creature"),
    do: {:ok, [{:or, [{:type, :artifact}, {:type, :creature}]}]}

  defp parse_discard_noncolor_filter("artifact or enchantment"),
    do: {:ok, [{:or, [{:type, :artifact}, {:type, :enchantment}]}]}

  defp parse_discard_noncolor_filter(desc) do
    cond do
      Map.has_key?(@discard_card_filter_types, desc) ->
        {:ok, [{:type, Map.fetch!(@discard_card_filter_types, desc)}]}

      Subtypes.permanent_subtype?(desc) or Subtypes.spell_subtype?(desc) ->
        {:ok, [{:subtype, desc}]}

      true ->
        :error
    end
  end

  defp parse_sacrifice_cost_phrase(phrase, seg) do
    cleaned = String.replace_suffix(String.trim(phrase), " you control", "")

    cond do
      String.contains?(cleaned, " or ") ->
        parse_sacrifice_disjunction(cleaned, seg)

      match = Regex.run(~r/\A(a|an|another|one|1) (.+)\z/u, cleaned) ->
        parse_sacrifice_singular(match, seg)

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) (other )?(.+)\z/u, cleaned) ->
        parse_sacrifice_plural(match, seg)

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_sacrifice_singular([_, art, desc], seg) do
    with {:ok, body_preds} <- parse_cost_singular_descriptor(desc, seg) do
      preds = maybe_append_other(body_preds, art == "another")
      {:ok, {:sacrifice, wrap_controlled_permanent(preds), 1}}
    end
  end

  defp parse_sacrifice_plural([_, n_raw, other_str, desc], seg) do
    with {:ok, n} <- parse_value(:plural_number, n_raw, %{}),
         {:ok, body_preds} <- parse_cost_plural_descriptor(desc, seg) do
      preds = maybe_append_other(body_preds, other_str != "")
      {:ok, {:sacrifice, wrap_controlled_permanent(preds), n}}
    end
  end

  defp maybe_append_other(preds, true), do: preds ++ [:other]
  defp maybe_append_other(preds, false), do: preds

  defp parse_sacrifice_disjunction(cleaned, seg) do
    raw_parts = String.split(cleaned, " or ") |> Enum.map(&String.trim/1)
    {shared_other?, parts} = extract_shared_another_prefix(raw_parts)

    parsed =
      Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
        case parse_disjunct_singular_cost(part, seg) do
          {:ok, pred} -> {:cont, {:ok, acc ++ [pred]}}
          {:error, _} = err -> {:halt, err}
        end
      end)

    case parsed do
      {:ok, preds} when length(preds) >= 2 ->
        body = maybe_append_other([{:or, preds}], shared_other?)
        {:ok, {:sacrifice, wrap_controlled_permanent(body), 1}}

      _ ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp extract_shared_another_prefix(["another " <> first_rest | rest] = raw_parts) do
    if Enum.any?(rest, &Regex.match?(~r/\A(?:a|an|another) /u, &1)) do
      {false, raw_parts}
    else
      {true, [first_rest | rest]}
    end
  end

  defp extract_shared_another_prefix(raw_parts), do: {false, raw_parts}

  defp parse_disjunct_singular_cost(part, seg) do
    {other?, desc} =
      case Regex.run(~r/\A(a|an|another) (.+)\z/u, part) do
        [_, art, rest] -> {art == "another", rest}
        nil -> {false, part}
      end

    with {:ok, body_preds} <- parse_cost_singular_descriptor(desc, seg) do
      preds = maybe_append_other(body_preds, other?)

      case preds do
        [single] -> {:ok, single}
        many -> {:ok, {:and, many}}
      end
    end
  end

  defp parse_tap_objects_cost_phrase(phrase, seg) do
    trimmed = String.trim(phrase)

    cond do
      match = Regex.run(~r/\A(an|another|one|1) untapped (.+)\z/u, trimmed) ->
        parse_tap_singular(match, seg)

      match = Regex.run(~r/\A([a-z]+|[1-9][0-9]*) (other )?untapped (.+)\z/u, trimmed) ->
        parse_tap_plural(match, seg)

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_tap_singular([_, art, desc], seg) do
    with {:ok, body_preds} <- parse_tap_singular_descriptor(desc, seg) do
      preds = maybe_append_other(body_preds, art == "another")
      {:ok, {:tap_objects, wrap_controlled_permanent(preds), 1}}
    end
  end

  defp parse_tap_plural([_, n_raw, other_str, desc], seg) do
    with {:ok, n} <- parse_value(:plural_number, n_raw, %{}),
         {:ok, body_preds} <- parse_tap_plural_descriptor(desc, seg) do
      preds = maybe_append_other(body_preds, other_str != "")
      {:ok, {:tap_objects, wrap_controlled_permanent(preds), n}}
    end
  end

  defp parse_tap_singular_descriptor(desc, seg) do
    if String.contains?(desc, " or ") do
      parse_tap_disjunction(String.split(desc, " or "), &parse_cost_singular_descriptor(&1, seg))
    else
      parse_cost_singular_descriptor(desc, seg)
    end
  end

  defp parse_tap_plural_descriptor(desc, seg) do
    if String.contains?(desc, " and/or ") do
      parse_tap_disjunction(
        String.split(desc, " and/or "),
        &parse_cost_plural_descriptor(&1, seg)
      )
    else
      parse_cost_plural_descriptor(desc, seg)
    end
  end

  defp parse_tap_disjunction(parts, parser) do
    parts
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      append_tap_disjunct(parser.(String.trim(part)), acc)
    end)
    |> case do
      {:ok, preds} -> {:ok, [{:or, preds}]}
      err -> err
    end
  end

  defp append_tap_disjunct({:ok, [single]}, acc), do: {:cont, {:ok, acc ++ [single]}}
  defp append_tap_disjunct({:ok, many}, acc), do: {:cont, {:ok, acc ++ [{:and, many}]}}
  defp append_tap_disjunct({:error, _} = err, _acc), do: {:halt, err}

  @cost_singular_type_preds %{
    "permanent" => [],
    "nonland permanent" => [{:not, {:type, :land}}],
    "creature" => [{:type, :creature}],
    "nontoken creature" => [{:type, :creature}, :nontoken],
    "artifact" => [{:type, :artifact}],
    "enchantment" => [{:type, :enchantment}],
    "land" => [{:type, :land}],
    "planeswalker" => [{:type, :planeswalker}],
    "token" => [:token],
    "creature token" => [{:type, :creature}, :token],
    "artifact token" => [{:type, :artifact}, :token]
  }

  @cost_plural_type_preds %{
    "permanents" => [],
    "nonland permanents" => [{:not, {:type, :land}}],
    "creatures" => [{:type, :creature}],
    "nontoken creatures" => [{:type, :creature}, :nontoken],
    "artifacts" => [{:type, :artifact}],
    "enchantments" => [{:type, :enchantment}],
    "lands" => [{:type, :land}],
    "planeswalkers" => [{:type, :planeswalker}],
    "tokens" => [:token],
    "creature tokens" => [{:type, :creature}, :token],
    "artifact tokens" => [{:type, :artifact}, :token]
  }

  defp parse_cost_singular_descriptor(desc, seg) do
    case Map.fetch(@cost_singular_type_preds, desc) do
      {:ok, preds} -> {:ok, preds}
      :error -> parse_cost_singular_subtype_desc(desc, seg)
    end
  end

  defp parse_cost_singular_subtype_desc(desc, seg) do
    cond do
      Subtypes.permanent_subtype?(desc) ->
        {:ok, [{:subtype, desc}]}

      match = Regex.run(~r/\A(Time Lord|[A-Z][A-Za-z'’-]*) token\z/u, desc) ->
        parse_subtype_token_desc(match, seg)

      match =
          Regex.run(
            ~r/\A(Time Lord|[A-Z][A-Za-z'’-]*) (creature|artifact|enchantment|land|planeswalker)\z/u,
            desc
          ) ->
        [_, sub, type_str] = match
        parse_correlated_subtype_type(sub, String.to_existing_atom(type_str), seg)

      true ->
        {:error, {:unknown_cost_element, seg}}
    end
  end

  defp parse_cost_plural_descriptor(desc, seg) do
    case Map.fetch(@cost_plural_type_preds, desc) do
      {:ok, preds} -> {:ok, preds}
      :error -> parse_cost_plural_subtype_desc(desc, seg)
    end
  end

  defp parse_cost_plural_subtype_desc(desc, seg) do
    cond do
      match = Regex.run(~r/\A(Time Lord|[A-Z][A-Za-z'’-]*) tokens\z/u, desc) ->
        parse_subtype_token_desc(match, seg)

      match =
          Regex.run(
            ~r/\A(Time Lord|[A-Z][A-Za-z'’-]*) (creatures|artifacts|enchantments|lands|planeswalkers)\z/u,
            desc
          ) ->
        [_, sub, plural_type] = match
        parse_correlated_subtype_type(sub, plural_card_type_atom(plural_type), seg)

      true ->
        parse_plural_subtype_cost_fallback(desc, seg)
    end
  end

  defp parse_subtype_token_desc([_, sub], seg) do
    if Subtypes.permanent_subtype?(sub),
      do: {:ok, [{:subtype, sub}, :token]},
      else: {:error, {:unknown_cost_element, seg}}
  end

  defp parse_correlated_subtype_type(sub, type_atom, seg) do
    if Subtypes.permanent_subtype?(sub) and
         Subtypes.correlated?(Subtypes.set_of(sub), [type_atom]),
       do: {:ok, [{:type, type_atom}, {:subtype, sub}]},
       else: {:error, {:unknown_cost_element, seg}}
  end

  defp parse_plural_subtype_cost_fallback(desc, seg) do
    case parse_value(:plural_subtype, desc, %{}) do
      {:ok, sub} -> {:ok, [{:subtype, sub}]}
      {:error, _} -> {:error, {:unknown_cost_element, seg}}
    end
  end

  defp plural_card_type_atom("creatures"), do: :creature
  defp plural_card_type_atom("artifacts"), do: :artifact
  defp plural_card_type_atom("enchantments"), do: :enchantment
  defp plural_card_type_atom("lands"), do: :land
  defp plural_card_type_atom("planeswalkers"), do: :planeswalker

  defp wrap_controlled_permanent(preds) do
    {:and, [:permanent] ++ preds ++ [{:controller, :you}]}
  end

  # --- Subject-domain dispatch and provenance tracing ---

  @subject_domains_by_slot_type %{
    player_subject: [:player],
    player_plural_subject: [:player_plural],
    player_singular_subject: [:player_singular],
    single_player_singular_subject: [:single_player_singular],
    object_subject: [:object],
    plural_object_subject: [:plural_object],
    plural_creature_target_subject: [:plural_creature_target],
    attached_creature_subject: [:attached_creature],
    spell_subject: [:spell],
    damage_subject: [:damage],
    static_singular: [:static_singular],
    static_single_ref: [:static_singular],
    static_plural: [:static_plural],
    enchant_filter: [:enchant],
    mass_object_subject: [:mass_object, :mass_creature],
    mass_creature_subject: [:mass_creature],
    stack_object_subject: [:stack_object],
    gy_return_subject: [:gy_return],
    gy_exile_subject: [:gy_exile, :gy_exile_mass],
    gy_exile_single_subject: [:gy_exile],
    gy_exile_multi_subject: [:gy_exile_multi],
    multi_target_object_subject: [:multi_target_object],
    gy_cast_subject: [:gy_cast],
    mass_singular_subject: [:mass_singular],
    mass_plural_subject: [:mass_plural],
    gy_flashback_subject: [:gy_flashback],
    gy_mass_subject: [:gy_mass],
    damageable_creature_subject: [:damageable_creature]
  }

  @grammar_domains_by_slot_type %{
    player_subject: [:player],
    player_plural_subject: [],
    player_singular_subject: [:player_singular],
    single_player_singular_subject: [:single_player_singular],
    object_subject: [:object],
    plural_object_subject: [:plural_object],
    plural_creature_target_subject: [:plural_creature_target],
    attached_creature_subject: [],
    spell_subject: [:spell],
    damage_subject: [:damage],
    static_singular: [:static_singular],
    static_single_ref: [],
    static_plural: [:static_plural],
    enchant_filter: [:enchant],
    mass_object_subject: [:mass_object],
    mass_creature_subject: [:mass_creature],
    stack_object_subject: [:stack_object],
    gy_return_subject: [:gy_return],
    gy_exile_subject: [:gy_exile, :gy_exile_mass],
    gy_exile_single_subject: [:gy_exile],
    gy_exile_multi_subject: [:gy_exile_multi],
    multi_target_object_subject: [:multi_target_object],
    gy_cast_subject: [:gy_cast],
    mass_singular_subject: [:mass_singular],
    mass_plural_subject: [:mass_plural],
    gy_flashback_subject: [:gy_flashback],
    gy_mass_subject: [:gy_mass],
    damageable_creature_subject: [:damageable_creature]
  }

  # Variant of `parse_value/3` used by `Preme.Templates.Matcher` that also returns
  # subject and nested template provenance (`subject_ids`, `nested_ids`, `breakdowns`)
  # for meaning dumps and template coverage attribution.
  @doc false
  @spec parse_value_with_trace(atom(), String.t(), map()) ::
          {:ok, term(),
           %{subject_ids: [String.t()], nested_ids: [String.t()], breakdowns: [map()]}}
          | {:error, term()}
  def parse_value_with_trace(:prevention_target, raw, slot_ctx) when is_binary(raw) do
    case String.trim(raw) do
      "{SELF}" ->
        {:ok, :self, empty_trace()}

      it when it in ["it", "It"] ->
        {:ok, {:anaphoric, :it}, empty_trace()}

      _ ->
        case match_subject_slot_with_trace(:damage_subject, raw, slot_ctx) do
          {:ok, {:objects_in, _, _}, _trace} -> {:error, {:invalid_prevention_target, raw}}
          other -> other
        end
    end
  end

  def parse_value_with_trace(:player_singular_subject, raw, slot_ctx) when is_binary(raw) do
    case String.downcase(String.trim(raw)) do
      "each opponent with no cards in hand" ->
        {:ok, {:players_matching, :opponent, {:zone_count_cmp, :hand, :eq, 0}}, empty_trace()}

      _ ->
        match_subject_slot_with_trace(:player_singular_subject, raw, slot_ctx)
    end
  end

  def parse_value_with_trace(type, raw, slot_ctx) when is_binary(raw) do
    if Map.has_key?(@subject_domains_by_slot_type, type) do
      match_subject_slot_with_trace(type, raw, slot_ctx)
    else
      parse_nested_or_plain_with_trace(type, raw, slot_ctx)
    end
  end

  defp empty_trace, do: %{subject_ids: [], nested_ids: [], breakdowns: []}

  defp subject_slot_regex(slot_type, slot_ctx) do
    {subs, _kws} = extract_slot_ctx(slot_ctx)
    flat_domains = Map.fetch!(@subject_domains_by_slot_type, slot_type)
    flat_entries = Enum.flat_map(flat_domains, &Map.get(subs, &1, []))
    flat_frag = if flat_entries == [], do: nil, else: subject_regex_union(flat_entries, slot_ctx)

    sp = extract_subject_parts(slot_ctx)

    grammar_frags =
      if sp do
        @grammar_domains_by_slot_type
        |> Map.fetch!(slot_type)
        |> Enum.map(&SubjectGrammar.domain_regex_fragment(&1, sp))
        |> Enum.reject(&(is_nil(&1) or &1 == "(?!x)x"))
      else
        []
      end

    case Enum.reject([flat_frag | grammar_frags], &is_nil/1) do
      [] -> "(?!x)x"
      frags -> Enum.join(frags, "|")
    end
  end

  defp match_subject_slot(slot_type, raw, slot_ctx) do
    case match_subject_slot_with_trace(slot_type, raw, slot_ctx) do
      {:ok, ir, _trace} -> {:ok, ir}
      {:error, _} = err -> err
    end
  end

  defp match_subject_slot_with_trace(slot_type, raw, slot_ctx) do
    {subs, _kws} = extract_slot_ctx(slot_ctx)
    flat_domains = Map.fetch!(@subject_domains_by_slot_type, slot_type)
    entries = Enum.flat_map(flat_domains, &Map.get(subs, &1, []))
    trimmed = String.trim(raw)

    flat_matches =
      entries
      |> Enum.sort_by(fn e ->
        {-Map.get(e, :literal_len, String.length(e.pattern)), length(Map.get(e, :slots, [])),
         e.id}
      end)
      |> Enum.flat_map(&match_subject_entry_with_trace(&1, trimmed, slot_ctx))

    grammar_matches =
      case extract_subject_parts(slot_ctx) do
        nil ->
          []

        sp ->
          @grammar_domains_by_slot_type
          |> Map.fetch!(slot_type)
          |> Enum.flat_map(&match_grammar_domain_with_trace(slot_type, &1, trimmed, sp))
      end

    case flat_matches ++ grammar_matches do
      [] ->
        {:error, {:unmatched_subject, raw}}

      [{:flat, id, ir, child_trace}] ->
        flat_bd = %{
          kind: :flat,
          slot_type: slot_type,
          phrase: trimmed,
          part_ids: [id],
          part_contributions: [{id, ir}],
          ir: ir
        }

        {:ok, ir,
         %{
           subject_ids: Enum.uniq([id | child_trace.subject_ids]),
           nested_ids: Enum.uniq(child_trace.nested_ids),
           breakdowns: [flat_bd | Map.get(child_trace, :breakdowns, [])]
         }}

      [{:grammar, ir, trace}] ->
        {:ok, ir, trace}

      many ->
        ids =
          Enum.flat_map(many, fn
            {:flat, id, _ir, _tr} -> [id]
            {:grammar, _ir, tr} -> tr.subject_ids
          end)

        {:error, {:ambiguous_subject, raw, Enum.uniq(ids)}}
    end
  end

  defp match_grammar_domain_with_trace(slot_type, domain, trimmed, sp) do
    case SubjectGrammar.parse_for_domain(domain, trimmed, sp) do
      {:ok, ir, trace} ->
        stamped =
          Enum.map(Map.get(trace, :breakdowns, []), fn bd ->
            Map.put(bd, :slot_type, slot_type)
          end)

        [{:grammar, ir, Map.put(trace, :breakdowns, stamped)}]

      {:error, _} ->
        []
    end
  end

  defp parse_subject_slots_with_trace(slots, captures, slot_ctx) do
    Enum.zip(slots, captures)
    |> Enum.reduce_while({:ok, %{}, empty_trace()}, fn {{name, type}, cap}, {:ok, acc, tr} ->
      case parse_value_with_trace(type, cap, slot_ctx) do
        {:ok, val, child_tr} ->
          {:cont, {:ok, Map.put(acc, name, val), merge_traces(tr, child_tr)}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
  end

  defp merge_traces(t1, t2) do
    %{
      subject_ids: Enum.uniq(t1.subject_ids ++ t2.subject_ids),
      nested_ids: Enum.uniq(t1.nested_ids ++ t2.nested_ids),
      breakdowns: Map.get(t1, :breakdowns, []) ++ Map.get(t2, :breakdowns, [])
    }
  end

  defp parse_nested_or_plain_with_trace(:quoted_ability, raw, %{library: library}) do
    trimmed = String.trim(raw)

    if trimmed == "" do
      {:error, {:empty_quoted_ability, raw}}
    else
      matches = quoted_ability_matches(library, trimmed)

      case matches do
        [{compiled, meta}] ->
          {:ok, stamp_command_source_zones(compiled), trace_from_meta(meta)}

        [] ->
          {:error, {:unsupported_quoted_ability, trimmed}}

        _ ->
          {:error, {:ambiguous_quoted_ability, trimmed, length(matches)}}
      end
    end
  end

  defp parse_nested_or_plain_with_trace(:granted_ability, raw, %{library: library}) do
    case match_granted_ability_with_meta(library, String.trim(raw)) do
      {:ok, compiled, meta} -> {:ok, compiled, trace_from_meta(meta)}
      {:error, _} = err -> err
    end
  end

  defp parse_nested_or_plain_with_trace(:token_ability, raw, %{library: library}) do
    case match_token_ability_with_meta(library, String.trim(raw)) do
      {:ok, compiled_list, meta} -> {:ok, compiled_list, trace_from_meta(meta)}
      {:error, _} = err -> err
    end
  end

  defp parse_nested_or_plain_with_trace(:station_body, raw, %{library: library}) do
    case match_station_body_with_meta(library, String.trim(raw)) do
      {:ok, compiled_list, meta} -> {:ok, compiled_list, trace_from_meta(meta)}
      {:error, _} = err -> err
    end
  end

  defp parse_nested_or_plain_with_trace(:delayed_body, raw, %{library: library} = slot_ctx) do
    event = Map.get(slot_ctx, :delayed_trigger_event, :cast_spell)
    filter = Map.get(slot_ctx, :delayed_trigger_filter, :any)
    Matcher.match_delayed_body_with_trace(library, String.trim(raw), event, filter)
  end

  defp parse_nested_or_plain_with_trace(:reflexive_body, raw, %{library: library}) do
    Matcher.match_reflexive_body_with_trace(library, String.trim(raw))
  end

  defp parse_nested_or_plain_with_trace(:keyword, raw, slot_ctx) do
    case parse_value(:keyword, raw, slot_ctx) do
      {:ok, kw} ->
        {:ok, kw, %{subject_ids: [], nested_ids: [keyword_template_id(kw)], breakdowns: []}}

      {:error, _} = err ->
        err
    end
  end

  defp parse_nested_or_plain_with_trace(:landwalk_keyword, raw, slot_ctx) do
    case parse_value(:landwalk_keyword, raw, slot_ctx) do
      {:ok, kw} ->
        {:ok, kw, %{subject_ids: [], nested_ids: [keyword_template_id(kw)], breakdowns: []}}

      {:error, _} = err ->
        err
    end
  end

  defp parse_nested_or_plain_with_trace(:keyword_list, raw, slot_ctx) do
    case parse_value(:keyword_list, raw, slot_ctx) do
      {:ok, kws} ->
        {:ok, kws,
         %{subject_ids: [], nested_ids: Enum.map(kws, &keyword_template_id/1), breakdowns: []}}

      {:error, _} = err ->
        err
    end
  end

  defp parse_nested_or_plain_with_trace(:permanent_trigger_filter, raw, slot_ctx) do
    case parse_value(:permanent_trigger_filter, raw, slot_ctx) do
      {:ok, {:predicate, {:and, parts}} = val} ->
        kw_ids =
          for {:keyword, atom} <- parts, is_atom(atom), do: "keyword:#{atom}"

        {:ok, val, %{subject_ids: [], nested_ids: Enum.uniq(kw_ids), breakdowns: []}}

      {:ok, val} ->
        {:ok, val, empty_trace()}

      {:error, _} = err ->
        err
    end
  end

  defp parse_nested_or_plain_with_trace(:copy_exceptions, raw, slot_ctx) do
    parse_copy_exceptions_with_trace(raw, slot_ctx)
  end

  defp parse_nested_or_plain_with_trace(type, raw, slot_ctx) do
    case parse_value(type, raw, slot_ctx) do
      {:ok, val} -> {:ok, val, empty_trace()}
      {:error, _} = err -> err
    end
  end

  defp keyword_template_id({:protection, :everything}), do: "keyword:protection_from_everything"
  defp keyword_template_id({:protection, _}), do: "keyword:protection_from"
  defp keyword_template_id({:hexproof_from, _}), do: "keyword:hexproof_from"
  defp keyword_template_id({:ward, _}), do: "keyword:ward"
  defp keyword_template_id({:toxic, _}), do: "keyword:toxic"
  defp keyword_template_id({:backup, _}), do: "keyword:backup"
  defp keyword_template_id(atom) when is_atom(atom), do: "keyword:#{atom}"

  defp trace_from_meta(meta) do
    %{
      subject_ids: Map.get(meta, :subject_template_ids, []),
      nested_ids: Map.get(meta, :template_ids, []) ++ Map.get(meta, :nested_template_ids, []),
      breakdowns: Map.get(meta, :subject_breakdowns, [])
    }
  end

  # --- Prevention recipients, sentence conditions, and trigger/copy filters ---

  defp parse_prevention_damage_recipient("you", _raw), do: {:ok, :controller}

  defp parse_prevention_damage_recipient("you or a permanent you control", _raw),
    do: {:ok, {:or, [:controller, {:and, [:permanent, {:controller, :you}]}]}}

  defp parse_prevention_damage_recipient("you or a creature you control", _raw),
    do: {:ok, {:or, [:controller, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}]}}

  defp parse_prevention_damage_recipient("a planeswalker you control", _raw),
    do: {:ok, {:and, [:permanent, {:type, :planeswalker}, {:controller, :you}]}}

  defp parse_prevention_damage_recipient("equipped creature", _raw),
    do: {:ok, {:and, [:attached, :permanent, {:type, :creature}]}}

  defp parse_prevention_damage_recipient(trimmed, raw) do
    case Regex.run(~r/\Aan? (Time Lord|[A-Z][A-Za-z'’-]*) creature you control\z/u, trimmed) do
      [_, st] ->
        if CreatureTypes.member?(st) do
          {:ok, {:and, [:permanent, {:type, :creature}, {:subtype, st}, {:controller, :you}]}}
        else
          {:error, {:invalid_prevention_damage_recipient, raw}}
        end

      _ ->
        {:error, {:invalid_prevention_damage_recipient, raw}}
    end
  end

  defp parse_sentence_if_condition("If " <> rest, raw) do
    if rest in ["it was kicked", "{SELF} was kicked"] do
      {:error, {:invalid_sentence_if_condition, raw}}
    else
      parse_sentence_if_rest(rest, raw)
    end
  end

  defp parse_sentence_if_condition(_trimmed, raw),
    do: {:error, {:invalid_sentence_if_condition, raw}}

  defp parse_sentence_if_rest("you attacked this turn", _raw),
    do: {:ok, {:attacked_this_turn, :controller}}

  defp parse_sentence_if_rest("a creature died this turn", _raw),
    do: {:ok, :creature_died_this_turn}

  defp parse_sentence_if_rest("an opponent lost life this turn", _raw),
    do: {:ok, {:lost_life_this_turn, :each_opponent}}

  defp parse_sentence_if_rest(rest, raw) do
    lower_if = "if " <> rest

    parsers = [
      fn -> parse_sentence_if_control_type_or_subtype(rest) end,
      fn -> parse_if_control_count(lower_if) end,
      fn -> parse_sentence_if_creature_power(rest) end,
      fn -> parse_sentence_if_total_power(rest) end,
      fn -> parse_if_gained_life(lower_if) end,
      fn -> parse_if_graveyard_count(lower_if) end,
      fn -> parse_if_battlefield_creatures(lower_if) end,
      fn -> parse_hand_or_exile_condition(rest) end
    ]

    Enum.find_value(parsers, {:error, {:invalid_sentence_if_condition, raw}}, fn f -> f.() end)
  end

  defp parse_sentence_if_control_type_or_subtype(rest) do
    cond do
      match =
          Regex.run(
            ~r/\Ayou control (another|an|a) (artifact|creature|enchantment|land|planeswalker|permanent)\z/,
            rest
          ) ->
        [_, det, noun] = match

        type_preds =
          if noun == "permanent",
            do: [:permanent],
            else: [:permanent, {:type, String.to_existing_atom(noun)}]

        parts = det_other_prefix(det) ++ type_preds ++ [{:controller, :you}]
        {:ok, {:exists, {:objects_in, :battlefield, {:and, parts}}}}

      match =
          Regex.run(
            ~r/\Ayou control (another|an|a) (Time Lord|[A-Z][A-Za-z'’-]*)\z/u,
            rest
          ) ->
        [_, det, st] = match

        if Subtypes.permanent_subtype?(st) do
          parts = det_other_prefix(det) ++ [:permanent, {:subtype, st}, {:controller, :you}]
          {:ok, {:exists, {:objects_in, :battlefield, {:and, parts}}}}
        else
          {:error, {:unknown_permanent_subtype_in_condition, st}}
        end

      true ->
        nil
    end
  end

  defp parse_sentence_if_creature_power(rest) do
    with [_, det, n_raw] <-
           Regex.run(
             ~r/\Ayou control (another|a) creature with power ([a-z]+|[1-9][0-9]*) or greater\z/,
             rest
           ),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      parts =
        det_other_prefix(det) ++
          [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]

      {:ok, {:exists, {:objects_in, :battlefield, {:and, parts}}}}
    else
      _ -> nil
    end
  end

  defp parse_sentence_if_total_power(rest) do
    with [_, n_raw] <-
           Regex.run(
             ~r/\Acreatures you control have total power ([a-z]+|[1-9][0-9]*) or greater\z/,
             rest
           ),
         {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
      {:ok,
       {:cmp, :gte,
        {:sum_stat, :power,
         {:objects_in, :battlefield,
          {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}}, n}}
    else
      _ -> nil
    end
  end

  defp parse_sacrifice_trigger_filter(trimmed, raw) do
    re =
      ~r/\A(\{SELF\} or )?(another|an|a) (nontoken )?(noncreature )?(?:(white|blue|black|red|green) )?(.+)\z/u

    with [_, self_or, det, nontoken, noncreature, color, noun] <- Regex.run(re, trimmed),
         true <- self_or == "" or det == "another",
         {:ok, base_preds, is_token?, is_creature?} <- parse_sacrifice_singular_noun(noun),
         true <- not (nontoken != "" and is_token?),
         true <- not (noncreature != "" and is_creature?) do
      preds =
        base_preds
        |> maybe_append_pred(nontoken != "", {:not, :token})
        |> maybe_append_pred(noncreature != "", {:not, {:type, :creature}})
        |> maybe_append_color_pred(color)

      pred = build_sacrifice_trigger_pred(self_or != "", det == "another", preds)
      {:ok, {:predicate, pred}}
    else
      _ -> {:error, {:invalid_sacrifice_trigger_filter, raw}}
    end
  end

  defp parse_sacrifice_singular_noun("permanent"), do: {:ok, [:permanent], false, false}

  defp parse_sacrifice_singular_noun("creature"),
    do: {:ok, [:permanent, {:type, :creature}], false, true}

  defp parse_sacrifice_singular_noun("artifact"),
    do: {:ok, [:permanent, {:type, :artifact}], false, false}

  defp parse_sacrifice_singular_noun("enchantment"),
    do: {:ok, [:permanent, {:type, :enchantment}], false, false}

  defp parse_sacrifice_singular_noun("land"),
    do: {:ok, [:permanent, {:type, :land}], false, false}

  defp parse_sacrifice_singular_noun("token"),
    do: {:ok, [:permanent, :token], true, false}

  defp parse_sacrifice_singular_noun(noun)
       when noun in ["artifact or creature", "creature or artifact"],
       do: {:ok, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}], false, true}

  defp parse_sacrifice_singular_noun("Clue or Food"),
    do: {:ok, [:permanent, {:or, [{:subtype, "Clue"}, {:subtype, "Food"}]}], false, false}

  defp parse_sacrifice_singular_noun(noun) do
    case Regex.run(
           ~r/\A(Blood|Clue|Food|Treasure|Junk|Map|Powerstone|Shard|Gold) token\z/,
           noun
         ) do
      [_, kind] ->
        {:ok, [:permanent, :token, {:subtype, kind}], true, false}

      nil ->
        if Subtypes.permanent_subtype?(noun) do
          {:ok, [:permanent, {:subtype, noun}], false, false}
        else
          :error
        end
    end
  end

  defp build_sacrifice_trigger_pred(true, _other?, preds),
    do: {:or, [:self, {:and, [:other | preds]}]}

  defp build_sacrifice_trigger_pred(false, true, preds),
    do: {:and, [:other | preds]}

  defp build_sacrifice_trigger_pred(false, false, [:permanent]),
    do: :permanent

  defp build_sacrifice_trigger_pred(false, false, preds),
    do: {:and, preds}

  defp maybe_append_pred(preds, true, pred), do: preds ++ [pred]
  defp maybe_append_pred(preds, false, _pred), do: preds

  defp maybe_append_color_pred(preds, ""), do: preds

  defp maybe_append_color_pred(preds, color_str),
    do: preds ++ [{:color, Map.fetch!(@card_color_map, color_str)}]

  defp parse_sacrifice_plural_filter(trimmed, raw) do
    with [_, other, nontoken, noun] <-
           Regex.run(~r/\A(other )?(nontoken )?(.+)\z/, trimmed),
         {:ok, base_preds, is_token?} <- parse_sacrifice_plural_noun(noun),
         true <- not (nontoken != "" and is_token?) do
      preds =
        if(other != "", do: [:other | base_preds], else: base_preds)
        |> maybe_append_pred(nontoken != "", {:not, :token})

      pred = if preds == [:permanent], do: :permanent, else: {:and, preds}
      {:ok, {:predicate, pred}}
    else
      _ -> {:error, {:invalid_sacrifice_plural_filter, raw}}
    end
  end

  defp parse_sacrifice_plural_noun("permanents"), do: {:ok, [:permanent], false}

  defp parse_sacrifice_plural_noun("creatures"),
    do: {:ok, [:permanent, {:type, :creature}], false}

  defp parse_sacrifice_plural_noun("artifacts"),
    do: {:ok, [:permanent, {:type, :artifact}], false}

  defp parse_sacrifice_plural_noun("enchantments"),
    do: {:ok, [:permanent, {:type, :enchantment}], false}

  defp parse_sacrifice_plural_noun("lands"), do: {:ok, [:permanent, {:type, :land}], false}
  defp parse_sacrifice_plural_noun("tokens"), do: {:ok, [:permanent, :token], true}
  defp parse_sacrifice_plural_noun("Clues"), do: {:ok, [:permanent, {:subtype, "Clue"}], false}
  defp parse_sacrifice_plural_noun("Foods"), do: {:ok, [:permanent, {:subtype, "Food"}], false}

  defp parse_sacrifice_plural_noun("Treasures"),
    do: {:ok, [:permanent, {:subtype, "Treasure"}], false}

  defp parse_sacrifice_plural_noun("Blood tokens"),
    do: {:ok, [:permanent, :token, {:subtype, "Blood"}], true}

  defp parse_sacrifice_plural_noun("Clue tokens"),
    do: {:ok, [:permanent, :token, {:subtype, "Clue"}], true}

  defp parse_sacrifice_plural_noun("Food tokens"),
    do: {:ok, [:permanent, :token, {:subtype, "Food"}], true}

  defp parse_sacrifice_plural_noun("Treasure tokens"),
    do: {:ok, [:permanent, :token, {:subtype, "Treasure"}], true}

  defp parse_sacrifice_plural_noun(_), do: :error

  defp parse_legendary_trigger_filter(trimmed, raw) do
    case Regex.run(
           ~r/\A(another|a) legendary (creature|permanent|Time Lord|[A-Z][A-Za-z'’-]*) you control\z/u,
           trimmed
         ) do
      [_, det, "creature"] ->
        parts =
          det_other_prefix(det) ++
            [:permanent, {:supertype, :legendary}, {:type, :creature}, {:controller, :you}]

        {:ok, {:predicate, {:and, parts}}}

      [_, det, "permanent"] ->
        parts =
          det_other_prefix(det) ++ [:permanent, {:supertype, :legendary}, {:controller, :you}]

        {:ok, {:predicate, {:and, parts}}}

      [_, det, st] ->
        if CreatureTypes.member?(st) do
          parts =
            det_other_prefix(det) ++
              [:permanent, {:supertype, :legendary}, {:subtype, st}, {:controller, :you}]

          {:ok, {:predicate, {:and, parts}}}
        else
          {:error, {:invalid_legendary_trigger_filter, raw}}
        end

      _ ->
        {:error, {:invalid_legendary_trigger_filter, raw}}
    end
  end

  defp parse_copy_permanent_filter("any creature on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:type, :creature}]}}

  defp parse_copy_permanent_filter("a creature you control", _raw),
    do: {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}}

  defp parse_copy_permanent_filter("a creature an opponent controls", _raw),
    do: {:ok, {:and, [:permanent, {:type, :creature}, {:controller, :opponent}]}}

  defp parse_copy_permanent_filter("an artifact or creature you control", _raw),
    do:
      {:ok,
       {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}, {:controller, :you}]}}

  defp parse_copy_permanent_filter("any artifact or creature on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :creature}]}]}}

  defp parse_copy_permanent_filter("any artifact on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:type, :artifact}]}}

  defp parse_copy_permanent_filter("any enchantment on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:type, :enchantment}]}}

  defp parse_copy_permanent_filter("an enchantment you control", _raw),
    do: {:ok, {:and, [:permanent, {:type, :enchantment}, {:controller, :you}]}}

  defp parse_copy_permanent_filter("any artifact or enchantment on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:or, [{:type, :artifact}, {:type, :enchantment}]}]}}

  defp parse_copy_permanent_filter("any land on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:type, :land}]}}

  defp parse_copy_permanent_filter("any nonland permanent on the battlefield", _raw),
    do: {:ok, {:and, [:permanent, {:not, {:type, :land}}]}}

  defp parse_copy_permanent_filter(trimmed, raw) do
    cond do
      match =
          Regex.run(
            ~r/\Aa creature you control with power ([a-z]+|[1-9][0-9]*) or greater\z/,
            trimmed
          ) ->
        [_, n_raw] = match

        with {:ok, n} <- parse_value(:pos_number, n_raw, %{}) do
          {:ok,
           {:and,
            [:permanent, {:type, :creature}, {:controller, :you}, {:stat_cmp, :power, :gte, n}]}}
        end

      match =
          Regex.run(
            ~r/\Aany (Time Lord|[A-Z][A-Za-z'’-]*) creature on the battlefield\z/u,
            trimmed
          ) ->
        [_, st] = match

        if CreatureTypes.member?(st) do
          {:ok, {:and, [:permanent, {:type, :creature}, {:subtype, st}]}}
        else
          {:error, {:invalid_copy_permanent_filter, raw}}
        end

      match =
          Regex.run(~r/\Aany (Time Lord|[A-Z][A-Za-z'’-]*) on the battlefield\z/u, trimmed) ->
        [_, st] = match

        if Subtypes.permanent_subtype?(st) do
          {:ok, {:and, [:permanent, {:subtype, st}]}}
        else
          {:error, {:invalid_copy_permanent_filter, raw}}
        end

      true ->
        {:error, {:invalid_copy_permanent_filter, raw}}
    end
  end
end
