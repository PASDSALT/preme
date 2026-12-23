defmodule Preme.Templates.Decoder.Tables do
  @moduledoc """
  Closed compile-time lookup tables and guardrail lists for YAML template decoding.

  Consumed by `Preme.Templates.Loader` and all sibling `Preme.Templates.Decoder.*`
  modules so every string-to-atom conversion during template loading goes through
  a finite compile-time map instead of minting atoms at runtime.

  `Preme.Templates.Loader.manifest_tables/0` delegates directly to
  `manifest_tables/0` here so manifest snapshots and gap checks read from the
  same tables as the decoder.
  """

  # Required YAML files loaded from a template directory (subject_parts.yaml is
  # loaded separately depending on manifest schema_version).
  @files [
    "manifest.yaml",
    "keywords.yaml",
    "subjects.yaml",
    "prefixes.yaml",
    "clauses.yaml",
    "abilities.yaml"
  ]

  # Standalone keywords accepted in keywords.yaml and keyword lists.
  @keyword_atoms %{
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
    "umbra_armor" => :umbra_armor,
    "flash" => :flash,
    "first_strike" => :first_strike,
    "double_strike" => :double_strike,
    "hexproof" => :hexproof,
    "prowess" => :prowess,
    "changeling" => :changeling,
    "devoid" => :devoid,
    "plainswalk" => :plainswalk,
    "islandwalk" => :islandwalk,
    "swampwalk" => :swampwalk,
    "mountainwalk" => :mountainwalk,
    "forestwalk" => :forestwalk,
    "artifact_landwalk" => :artifact_landwalk,
    "nonbasic_landwalk" => :nonbasic_landwalk,
    "legendary_landwalk" => :legendary_landwalk,
    "snow_forestwalk" => :snow_forestwalk,
    "snow_swampwalk" => :snow_swampwalk,
    "fear" => :fear,
    "shadow" => :shadow,
    "evolve" => :evolve,
    "mentor" => :mentor,
    "battle_cry" => :battle_cry,
    "enlist" => :enlist,
    "sunburst" => :sunburst,
    "ravenous" => :ravenous,
    "myriad" => :myriad,
    "living_weapon" => :living_weapon,
    "for_mirrodin" => :for_mirrodin,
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
    "convoke" => :convoke,
    "improvise" => :improvise,
    "delve" => :delve,
    "split_second" => :split_second,
    "fuse" => :fuse,
    "retrace" => :retrace,
    "jump_start" => :jump_start,
    "aftermath" => :aftermath
  }

  # Parameterized or non-bare keywords recognized in predicate `["keyword", k]`
  # queries even though they are not standalone entries in keywords.yaml.
  @queryable_keyword_atoms %{
    "cycling" => :cycling,
    "echo" => :echo,
    "unearth" => :unearth,
    "cumulative_upkeep" => :cumulative_upkeep,
    "encore" => :encore,
    "ninjutsu" => :ninjutsu,
    "bloodthirst" => :bloodthirst,
    "toxic" => :toxic,
    "backup" => :backup,
    "buyback" => :buyback,
    "dash" => :dash,
    "morph" => :morph,
    "megamorph" => :megamorph,
    "disguise" => :disguise,
    "madness" => :madness,
    "suspend" => :suspend,
    "foretell" => :foretell,
    "plot" => :plot
  }

  @verb_form_atoms %{
    "singular" => :singular,
    "plural" => :plural
  }

  @domain_atoms %{
    "player" => :player,
    "object" => :object,
    "mass_object" => :mass_object,
    "mass_creature" => :mass_creature,
    "mass_singular" => :mass_singular,
    "mass_plural" => :mass_plural,
    "stack_object" => :stack_object,
    "plural_object" => :plural_object,
    "plural_creature_target" => :plural_creature_target,
    "attached_creature" => :attached_creature,
    "spell" => :spell,
    "any" => :any,
    "static_singular" => :static_singular,
    "static_plural" => :static_plural,
    "enchant" => :enchant,
    "gy_return" => :gy_return,
    "gy_exile" => :gy_exile,
    "gy_exile_multi" => :gy_exile_multi,
    "gy_exile_mass" => :gy_exile_mass,
    "gy_cast" => :gy_cast,
    "gy_flashback" => :gy_flashback,
    "gy_mass" => :gy_mass,
    "multi_target_object" => :multi_target_object
  }

  # Subject domains whose IR entries decode as predicates rather than subjects.
  @predicate_domains [:static_singular, :static_plural, :enchant, :attached_creature]
  @allowed_subject_slot_types [
    :pos_number,
    :plural_number,
    :number,
    :creature_type,
    :plural_subtype,
    :color,
    :counter_kind,
    :keyword
  ]
  # Named `let` bindings permitted across effect instructions and value/condition IR.
  @let_var_atoms %{
    "destroyed" => :destroyed,
    "milled" => :milled,
    "exiled" => :exiled,
    "those" => :those,
    "moved" => :moved,
    "sac" => :sac,
    "tokens" => :tokens,
    "lost" => :lost,
    "copy" => :copy,
    "dmg" => :dmg,
    "revealed_value" => :revealed_value,
    "rev_n" => :rev_n
  }
  @slot_id_atoms %{"t1" => :t1, "t2" => :t2, "t3" => :t3, "t4" => :t4}
  @timing_atoms %{"sorcery" => :sorcery, "instant" => :instant}
  @target_constraint_atoms %{
    "different_controllers" => :different_controllers,
    "same_zone" => :same_zone
  }
  @cmp_op_atoms %{
    "eq" => :eq,
    "neq" => :neq,
    "lt" => :lt,
    "lte" => :lte,
    "gt" => :gt,
    "gte" => :gte
  }
  @caster_atoms %{"you" => :you, "opponent" => :opponent, "any" => :any}
  @during_atoms %{"your_turn" => :your_turn, "opponents_turn" => :opponents_turn}

  @ability_kind_atoms %{
    "activated" => :activated,
    "triggered" => :triggered,
    "static" => :static,
    "spell" => :spell,
    "replacement" => :replacement,
    "prevention" => :prevention,
    "keyword" => :keyword,
    "kicker" => :kicker,
    "enchant" => :enchant,
    "flashback" => :flashback,
    "bestow" => :bestow,
    "cost_reduction" => :cost_reduction,
    "additional_cost" => :additional_cost,
    "alternative_cost" => :alternative_cost,
    "cast_restriction" => :cast_restriction,
    "cast_permission" => :cast_permission,
    "conditional_flash_cost" => :conditional_flash_cost,
    "conditional_flash_sacrifice" => :conditional_flash_sacrifice,
    "opening_hand" => :opening_hand,
    "deck_rule" => :deck_rule,
    "station_striation" => :station_striation,
    "buyback" => :buyback,
    "dash" => :dash,
    "morph" => :morph,
    "disguise" => :disguise,
    "madness" => :madness,
    "suspend" => :suspend,
    "foretell" => :foretell,
    "plot" => :plot
  }

  @zone_atoms %{
    "battlefield" => :battlefield,
    "hand" => :hand,
    "your_hand" => :your_hand,
    "opponents_hands" => :opponents_hands,
    "graveyard" => :graveyard,
    "your_graveyard" => :your_graveyard,
    "opponents_graveyards" => :opponents_graveyards,
    "all_graveyards" => :all_graveyards,
    "exile" => :exile,
    "battlefield_and_exile" => :battlefield_and_exile,
    "library" => :library,
    "your_library" => :your_library,
    "your_top_of_library" => :your_top_of_library,
    "stack" => :stack,
    "command" => :command
  }

  @zone_dest_atoms %{
    "hand" => :hand,
    "graveyard" => :graveyard,
    "exile" => :exile,
    "battlefield" => :battlefield,
    "library" => :library
  }

  @subject_atoms %{
    "your_top_card" => :your_top_card,
    "self" => :self,
    "grantor" => :grantor,
    "enchanted_object" => :enchanted_object,
    "equipped_creature" => :equipped_creature,
    "controller" => :controller,
    "owner" => :owner,
    "active_player" => :active_player,
    "each_player" => :each_player,
    "each_opponent" => :each_opponent,
    "triggering_object" => :triggering_object,
    "triggering_player" => :triggering_player,
    "sacrificed_cost_object" => :sacrificed_cost_object,
    "convoking_creatures" => :convoking_creatures
  }

  @predicate_atoms %{
    "any" => :any,
    "any_target" => :any_target,
    "self" => :self,
    "other" => :other,
    "attached" => :attached,
    "permanent" => :permanent,
    "nonland_permanent" => :nonland_permanent,
    "suspended_card" => :suspended_card,
    "spell" => :spell,
    "cast_spell" => :cast_spell,
    "cast_from_own_hand" => :cast_from_own_hand,
    "creature_spell" => :creature_spell,
    "noncreature_spell" => :noncreature_spell,
    "stack_object" => :stack_object,
    "single_target" => :single_target,
    "tapped" => :tapped,
    "controller_dealt_combat_damage_by_self_this_turn" =>
      :controller_dealt_combat_damage_by_self_this_turn,
    "player" => :player,
    "opponent" => :opponent,
    "token" => :token,
    "nontoken" => :nontoken,
    "card" => :card,
    "permanent_card" => :permanent_card,
    "attacking_or_blocking" => :attacking_or_blocking,
    "attacking" => :attacking,
    "dealt_damage_by_self_this_turn" => :dealt_damage_by_self_this_turn,
    "was_dealt_damage" => :was_dealt_damage,
    "put_in_graveyard_this_turn" => :put_in_graveyard_this_turn,
    "face_down" => :face_down,
    "has_adventure" => :has_adventure,
    "activated_ability" => :activated_ability,
    "triggered_ability" => :triggered_ability,
    "controller" => :controller
  }

  @card_type_atoms %{
    "artifact" => :artifact,
    "creature" => :creature,
    "enchantment" => :enchantment,
    "instant" => :instant,
    "land" => :land,
    "planeswalker" => :planeswalker,
    "sorcery" => :sorcery,
    "battle" => :battle,
    "kindred" => :kindred
  }

  @supertype_atoms %{
    "basic" => :basic,
    "legendary" => :legendary,
    "snow" => :snow,
    "world" => :world,
    "ongoing" => :ongoing
  }

  @card_color_atoms %{
    "white" => :white,
    "blue" => :blue,
    "black" => :black,
    "red" => :red,
    "green" => :green
  }

  @controller_rel_atoms %{
    "you" => :you,
    "opponent" => :opponent,
    "triggering_player" => :triggering_player
  }

  @owner_rel_atoms %{
    "you" => :you,
    "opponent" => :opponent
  }

  @duration_atoms %{
    "until_end_of_turn" => :until_end_of_turn,
    "until_end_of_your_next_turn" => :until_end_of_your_next_turn,
    "permanent" => :permanent
  }

  @rule_mod_atoms %{
    "cant_attack" => :cant_attack,
    "cant_block" => :cant_block,
    "cant_attack_alone" => :cant_attack_alone,
    "cant_block_alone" => :cant_block_alone,
    "must_attack" => :must_attack,
    "max_one_blocker" => :max_one_blocker,
    "defender_requires_island" => :defender_requires_island,
    "must_be_blocked" => :must_be_blocked,
    "cant_lose" => :cant_lose,
    "cant_win" => :cant_win,
    "cant_be_countered" => :cant_be_countered,
    "cant_gain_life" => :cant_gain_life,
    "doesnt_untap_in_untap_step" => :doesnt_untap_in_untap_step,
    "cant_cycle" => :cant_cycle,
    "cant_be_regenerated" => :cant_be_regenerated,
    "can_block_shadow_as_shadow" => :can_block_shadow_as_shadow,
    "can_block_shadow_ignore" => :can_block_shadow_ignore,
    "block_any_number" => :block_any_number,
    "foretell_any_turn" => :foretell_any_turn
  }

  @mana_atoms %{
    "W" => :W,
    "U" => :U,
    "B" => :B,
    "R" => :R,
    "G" => :G,
    "C" => :C
  }

  @life_dir_atoms %{
    "gain" => :gain,
    "lose" => :lose
  }

  # Static replacement and battlefield-entry event/target/transform vocabularies.
  @replacement_event_atoms %{
    "enters_battlefield" => :enters_battlefield,
    "turned_face_up" => :turned_face_up
  }

  @replacement_applies_atoms %{
    "self" => :self
  }

  @replacement_transform_atoms %{
    "tapped" => :tapped
  }

  @trigger_event_atoms %{
    "enters_battlefield" => :enters_battlefield,
    "dies" => :dies,
    "leaves_battlefield" => :leaves_battlefield,
    "sacrificed" => :sacrificed,
    "state_trigger" => :state_trigger,
    "life_gained" => :life_gained,
    "life_lost" => :life_lost,
    "draws_card" => :draws_card,
    "attacks" => :attacks,
    "attacks_alone" => :attacks_alone,
    "blocks" => :blocks,
    "becomes_blocked" => :becomes_blocked,
    "blocks_creature" => :blocks_creature,
    "becomes_blocked_by" => :becomes_blocked_by,
    "activates_nonmana_ability" => :activates_nonmana_ability,
    "cast_spell" => :cast_spell,
    "becomes_targeted" => :becomes_targeted,
    "becomes_tapped" => :becomes_tapped,
    "becomes_untapped" => :becomes_untapped,
    "counters_put" => :counters_put,
    "player_counters_added" => :player_counters_added,
    "explores" => :explores,
    "discards_card" => :discards_card,
    "cycled" => :cycled,
    "turned_face_up" => :turned_face_up,
    "became_plotted" => :became_plotted,
    "foretold" => :foretold,
    "investigate" => :investigate,
    "sacrificed_batch" => :sacrificed_batch,
    "time_counter_removed" => :time_counter_removed,
    "last_time_counter_removed" => :last_time_counter_removed
  }

  @step_atoms %{
    "upkeep" => :upkeep,
    "draw" => :draw,
    "beginning_of_combat" => :beginning_of_combat,
    "end_of_combat" => :end_of_combat,
    "end_step" => :end_step,
    "cleanup" => :cleanup
  }

  @trigger_filter_atoms %{
    "self" => :self,
    "controller" => :controller,
    "opponent" => :opponent,
    "any" => :any
  }

  @continuation_mode_atoms %{
    "any" => :any,
    "and_controller_only" => :and_controller_only,
    "and_self_only" => :and_self_only,
    "and_singular_player_only" => :and_singular_player_only,
    "then_singular_player_only" => :then_singular_player_only
  }

  @object_stat_atoms %{
    "power" => :power,
    "toughness" => :toughness,
    "mana_value" => :mana_value,
    "color_count" => :color_count
  }

  @search_dest_atoms %{
    "battlefield" => :battlefield,
    "hand" => :hand,
    "your_hand" => :your_hand,
    "graveyard" => :graveyard,
    "library_top" => :library_top,
    "exile" => :exile
  }

  @counter_dir_atoms %{
    "add" => :add,
    "remove" => :remove
  }

  @predefined_token_atoms %{
    "treasure" => :treasure,
    "food" => :food,
    "clue" => :clue,
    "blood" => :blood,
    "gold" => :gold,
    "powerstone" => :powerstone,
    "junk" => :junk,
    "shard" => :shard,
    "lander" => :lander,
    "mutagen" => :mutagen,
    "vibranium" => :vibranium,
    "heartwood" => :heartwood,
    "map" => :map
  }

  # Counter-kind strings exported to manifest_tables/0 (runtime decoding in
  # Expressions.decode_counter_kind_ir/1 validates against Preme.Characteristics).
  @counter_kind_strings MapSet.new([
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

  # CR 608.2c-d: Conditional, optional, bound-variable, and multi-sentence clauses never
  # compile `compiled_no_dot`, so trailing " and " / ", then " / " if " cannot escape the
  # conditional/optional scope or wrap multiple sentences.
  @no_dot_blocked_tags [
    :if,
    :may,
    :may_pay_cost,
    :counter_unless_pays,
    :unless_player_acts,
    :remove_counter_if_you_do,
    :create_delayed_trigger,
    :cast_from_objects,
    :let,
    :let_objects,
    :let_int,
    :seq
  ]

  # --- Internal table accessors for Loader and sibling Decoder.* modules ---

  @doc false
  def files, do: @files
  @doc false
  def keyword_atoms, do: @keyword_atoms
  @doc false
  def queryable_keyword_atoms, do: @queryable_keyword_atoms
  @doc false
  def verb_form_atoms, do: @verb_form_atoms
  @doc false
  def domain_atoms, do: @domain_atoms
  @doc false
  def predicate_domains, do: @predicate_domains
  @doc false
  def allowed_subject_slot_types, do: @allowed_subject_slot_types
  @doc false
  def let_var_atoms, do: @let_var_atoms
  @doc false
  def slot_id_atoms, do: @slot_id_atoms
  @doc false
  def timing_atoms, do: @timing_atoms
  @doc false
  def target_constraint_atoms, do: @target_constraint_atoms
  @doc false
  def cmp_op_atoms, do: @cmp_op_atoms
  @doc false
  def caster_atoms, do: @caster_atoms
  @doc false
  def during_atoms, do: @during_atoms
  @doc false
  def ability_kind_atoms, do: @ability_kind_atoms
  @doc false
  def zone_atoms, do: @zone_atoms
  @doc false
  def zone_dest_atoms, do: @zone_dest_atoms
  @doc false
  def subject_atoms, do: @subject_atoms
  @doc false
  def predicate_atoms, do: @predicate_atoms
  @doc false
  def card_type_atoms, do: @card_type_atoms
  @doc false
  def supertype_atoms, do: @supertype_atoms
  @doc false
  def card_color_atoms, do: @card_color_atoms
  @doc false
  def controller_rel_atoms, do: @controller_rel_atoms
  @doc false
  def owner_rel_atoms, do: @owner_rel_atoms
  @doc false
  def duration_atoms, do: @duration_atoms
  @doc false
  def rule_mod_atoms, do: @rule_mod_atoms
  @doc false
  def mana_atoms, do: @mana_atoms
  @doc false
  def life_dir_atoms, do: @life_dir_atoms
  @doc false
  def replacement_event_atoms, do: @replacement_event_atoms
  @doc false
  def replacement_applies_atoms, do: @replacement_applies_atoms
  @doc false
  def replacement_transform_atoms, do: @replacement_transform_atoms
  @doc false
  def trigger_event_atoms, do: @trigger_event_atoms
  @doc false
  def step_atoms, do: @step_atoms
  @doc false
  def trigger_filter_atoms, do: @trigger_filter_atoms
  @doc false
  def continuation_mode_atoms, do: @continuation_mode_atoms
  @doc false
  def object_stat_atoms, do: @object_stat_atoms
  @doc false
  def search_dest_atoms, do: @search_dest_atoms
  @doc false
  def counter_dir_atoms, do: @counter_dir_atoms
  @doc false
  def predefined_token_atoms, do: @predefined_token_atoms
  @doc false
  def no_dot_blocked_tags, do: @no_dot_blocked_tags

  @doc """
  Returns the map of closed lookup tables and guardrail lists exposed via
  `Preme.Templates.Loader.manifest_tables/0` for compiler manifest snapshots
  and mechanical gap checks.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      files: @files,
      keyword_atoms: @keyword_atoms,
      verb_form_atoms: @verb_form_atoms,
      domain_atoms: @domain_atoms,
      predicate_domains: @predicate_domains,
      allowed_subject_slot_types: @allowed_subject_slot_types,
      let_var_atoms: @let_var_atoms,
      slot_id_atoms: @slot_id_atoms,
      timing_atoms: @timing_atoms,
      target_constraint_atoms: @target_constraint_atoms,
      cmp_op_atoms: @cmp_op_atoms,
      caster_atoms: @caster_atoms,
      during_atoms: @during_atoms,
      ability_kind_atoms: @ability_kind_atoms,
      zone_atoms: @zone_atoms,
      zone_dest_atoms: @zone_dest_atoms,
      subject_atoms: @subject_atoms,
      predicate_atoms: @predicate_atoms,
      card_type_atoms: @card_type_atoms,
      supertype_atoms: @supertype_atoms,
      card_color_atoms: @card_color_atoms,
      controller_rel_atoms: @controller_rel_atoms,
      owner_rel_atoms: @owner_rel_atoms,
      duration_atoms: @duration_atoms,
      rule_mod_atoms: @rule_mod_atoms,
      mana_atoms: @mana_atoms,
      life_dir_atoms: @life_dir_atoms,
      replacement_event_atoms: @replacement_event_atoms,
      replacement_applies_atoms: @replacement_applies_atoms,
      replacement_transform_atoms: @replacement_transform_atoms,
      trigger_event_atoms: @trigger_event_atoms,
      step_atoms: @step_atoms,
      trigger_filter_atoms: @trigger_filter_atoms,
      continuation_mode_atoms: @continuation_mode_atoms,
      object_stat_atoms: @object_stat_atoms,
      search_dest_atoms: @search_dest_atoms,
      counter_dir_atoms: @counter_dir_atoms,
      predefined_token_atoms: @predefined_token_atoms,
      counter_kind_strings: MapSet.to_list(@counter_kind_strings) |> Enum.sort(),
      no_dot_blocked_tags: @no_dot_blocked_tags
    }
  end
end
