defmodule Preme.IR.Op do
  @moduledoc """
  Closed, orthogonal Intermediate Representation (IR) AST specification for
  compiled card abilities, effects, expressions, costs, continuous
  modifications, replacement transforms, and deck-construction rules.

  ## Architectural Role

  `Preme.IR.Op` is a pure specification module with no runtime dependency on
  `Preme.GameState`, `Preme.Characteristics`, or `Preme.Effects`:

    * Template compilation produces values conforming to `t:ability/0` and
      `t:t/0`.
    * `Preme.IR.Validator` structurally validates every AST node against closed
      whitelists, rejecting unknown tags and forbidding arbitrary callback or
      MFA escape hatches so no ability can silently no-op.
    * `Preme.IR.Eval` evaluates `t:subject_expr/0`, `t:value_expr/0`, and
      `t:cond_expr/0` against game state and execution context.
    * `Preme.Effects.VM` interprets `t:t/0` (`t:atomic_op/0` and
      `t:combinator_op/0`), and `Preme.Layers` applies `t:modification/0`.

  ## Core AST Families

    * **Expressions:** `t:value_expr/0` (integers), `t:cond_expr/0` (booleans),
      `t:subject_expr/0` (object and player references), and `t:player_cond/0`
      (per-player filters).
    * **Effects:** `t:t/0`, composed from `t:atomic_op/0` and
      `t:combinator_op/0` (`:seq`, `:if`, `:may`, `:let`, `:let_objects`,
      `:let_int`).
    * **Abilities & modifiers:** `t:ability/0`, `t:modification/0`,
      `t:cost_element/0`, `t:trigger_event/0`, `t:replacement_transform/0`, and
      `t:deck_rule/0`.
  """

  alias Preme.CardDefinition
  alias Preme.ManaCost
  alias Preme.ModeSpec
  alias Preme.Predicate
  alias Preme.TargetSpec

  @typedoc "Single mana type atom (white, blue, black, red, green, or colorless; CR 106.1)."
  @type mana_type :: :W | :U | :B | :R | :G | :C

  @typedoc "Integer comparison operator used in `t:cond_expr/0` and `t:player_cond/0`."
  @type cmp_op :: :eq | :neq | :lt | :lte | :gt | :gte

  @typedoc "Lifetime of a registered continuous, replacement, or prevention effect (CR 611.2a)."
  @type duration :: :until_end_of_turn | :until_end_of_your_next_turn | :permanent

  @typedoc "Destination zone tag accepted by zone-movement ops and count queries."
  @type zone_dest :: :hand | :graveyard | :exile | :battlefield | :library

  @typedoc "Parameterless keyword ability atom recognized by the rules engine (CR 702)."
  @type keyword_atom ::
          :flying
          | :reach
          | :trample
          | :vigilance
          | :lifelink
          | :deathtouch
          | :haste
          | :menace
          | :defender
          | :indestructible
          | :umbra_armor
          | :flash
          | :first_strike
          | :double_strike
          | :hexproof
          | :prowess
          | :changeling
          | :devoid
          | :plainswalk
          | :islandwalk
          | :swampwalk
          | :mountainwalk
          | :forestwalk
          | :artifact_landwalk
          | :nonbasic_landwalk
          | :legendary_landwalk
          | :snow_forestwalk
          | :snow_swampwalk
          | :fear
          | :shadow
          | :evolve
          | :mentor
          | :battle_cry
          | :enlist
          | :sunburst
          | :ravenous
          | :myriad
          | :living_weapon
          | :for_mirrodin
          | :exalted
          | :cascade
          | :storm
          | :conspire
          | :cycling
          | :echo
          | :unearth
          | :bestow
          | :equip
          | :shroud
          | :horsemanship
          | :flanking
          | :rebound
          | :encore
          | :ninjutsu
          | :cumulative_upkeep
          | :bloodthirst_x
          | :wither
          | :infect
          | :persist
          | :undying
          | :intimidate
          | :skulk
          | :unleash
          | :riot
          | :convoke
          | :improvise
          | :delve
          | :buyback
          | :dash
          | :morph
          | :megamorph
          | :disguise
          | :madness
          | :suspend
          | :foretell
          | :plot
          | :split_second
          | :fuse
          | :retrace
          | :jump_start
          | :aftermath

  @typedoc """
  Keyword ability entry on a card, token, or layer-6 grant: either a bare
  `t:keyword_atom/0` or a parameterized keyword tuple (such as ward, crew,
  protection, hexproof-from, or numeric/cost-bearing keywords).
  """
  @type keyword_entry ::
          keyword_atom()
          | {:hexproof_from, Predicate.t()}
          | {:ward, [cost_element()]}
          | {:crew, pos_integer()}
          | {:bushido, pos_integer()}
          | {:soulshift, non_neg_integer()}
          | {:bloodthirst, pos_integer()}
          | {:toxic, pos_integer()}
          | {:afterlife, pos_integer()}
          | {:dredge, pos_integer()}
          | {:mobilize, pos_integer()}
          | {:fabricate, pos_integer()}
          | {:renown, pos_integer()}
          | {:modular, pos_integer()}
          | {:graft, pos_integer()}
          | {:devour, pos_integer()}
          | {:rampage, pos_integer()}
          | {:squad | :offspring, Preme.ManaCost.normalized()}
          | {:casualty, pos_integer()}
          | {:fading, pos_integer()}
          | {:vanishing, pos_integer()}
          | {:backup, pos_integer()}
          | {:typecycling, String.t()}
          | {:protection, :everything | Predicate.t()}
          | {:protection, Predicate.t(), {:exempt, non_neg_integer()}}

  @typedoc """
  Layer-4 type-changing specification (CR 613.1d, CR 205.1a–b) controlling
  whether card types and subtypes are kept, replaced (`:set`), or appended
  (`:add`), plus whether all creature types are granted.
  """
  @type type_change_spec :: %{
          optional(:card_types) => :keep | {:set | :add, [CardDefinition.card_type()]},
          optional(:subtypes) => :keep | {:set | :add, [String.t() | {:chosen, :creature_type}]},
          optional(:all_creature_types?) => boolean()
        }

  @typedoc """
  Single continuous-effect modification applied by `Preme.Layers` (layers 2–7;
  CR 613.1), player-level keyword grants, or static game-rule restrictions and
  permissions (`{:rule, ...}`).
  """
  @type modification ::
          {:layer2,
           {:set_controller,
            :source_controller | :chosen_opponent | {:player, term()} | subject_expr()}}
          | {:layer3, {:set_name, String.t()}}
          | {:layer4, {:type_change, type_change_spec()}}
          | {:layer5, {:set_colors, [ManaCost.card_color()]}}
          | {:layer6, {:grant_keyword, keyword_entry()}}
          | {:layer6, {:grant_protection, [Predicate.t()], :exempt_self}}
          | {:layer6, {:grant_protection_chosen_color, :normal | :exempt_self}}
          | {:layer6, :lose_all_abilities}
          | {:layer6, {:grant_ability, ability()}}
          | {:layer6, :grant_madness_equal_mana_cost}
          | {:layer7a, {:set_pt_cda, value_expr()}}
          | {:layer7a, {:set_pt_cda_pair, value_expr(), value_expr()}}
          | {:layer7a, {:set_cda_power, value_expr()}}
          | {:layer7b, {:set_base_pt, {non_neg_integer(), non_neg_integer()}}}
          | {:layer7c, {:modify_pt, {value_expr(), value_expr()}}}
          | {:layer7c, {:modify_pt_scaled, {integer(), integer()}, value_expr()}}
          | {:player, {:grant_keyword, :hexproof | :shroud | {:protection, Predicate.t()}}}
          | {:rule,
             :cant_attack
             | :cant_block
             | :cant_attack_alone
             | :cant_block_alone
             | :must_attack
             | {:must_attack_player, term()}
             | :max_one_blocker
             | :defender_requires_island
             | :must_be_blocked
             | :cant_lose
             | :cant_win
             | :cant_gain_life
             | :doesnt_untap_in_untap_step
             | :cant_be_countered
             | {:set_max_hand_size, :infinity}
             | {:block_non_mana_activated_abilities, {:chosen, :card_name}}
             | {:cant_be_countered_filter, Predicate.t()}
             | {:cant_be_blocked_by, Predicate.t()}
             | :can_block_shadow_as_shadow
             | :can_block_shadow_ignore
             | {:can_block_only, Predicate.t()}
             | {:cant_block_attackers, Predicate.t()}
             | {:cant_block_object, subject_expr() | non_neg_integer()}
             | {:cost_reduction, map()}
             | {:cost_increase, map()}
             | {:alt_cost_permission, map()}
             | {:play_permission, map()}
             | {:conditional_flash, Predicate.t()}
             | {:extra_land_plays, pos_integer()}
             | {:look_top_of_library, :you}
             | {:spend_any_mana, Predicate.t()}
             | {:ignore_landwalk, keyword_atom()}
             | :cant_cycle
             | :cant_be_regenerated
             | {:cycling_cost_reduction, ManaCost.normalized()}
             | {:ninjutsu_cost_reduction, ManaCost.normalized()}
             | {:block_additional, pos_integer()}
             | :block_any_number
             | {:buyback_cost_reduction, ManaCost.normalized()}
             | {:dash_cost_reduction, ManaCost.normalized()}
             | {:morph_cost_increase, ManaCost.normalized()}
             | {:foretell_cost_reduction, ManaCost.normalized()}
             | :foretell_any_turn
             | {:cant_attack_player, :controller}
             | {:cant_attack_player_or_planeswalkers, :controller}}

  @typedoc "Numeric characteristic or counter key readable via `{:object_stat, key, subj}`."
  @type object_stat_key ::
          :power | :toughness | :mana_value | :color_count | {:counters, String.t()}

  @typedoc """
  Integer-valued expression AST evaluated by `Preme.IR.Eval.eval_int_checked/4`
  (and `{:divided, slot_id}` for divided effect distributions).
  """
  @type value_expr ::
          {:entry_copy_count, term()}
          | integer()
          | :x
          | {:neg, value_expr()}
          | {:add, value_expr(), value_expr()}
          | {:sub, value_expr(), value_expr()}
          | {:mul, value_expr(), value_expr()}
          | {:min, value_expr(), value_expr()}
          | {:max, value_expr(), value_expr()}
          | {:if, cond_expr(), value_expr(), value_expr()}
          | {:object_stat, object_stat_key(), subject_expr()}
          | {:life_total, subject_expr()}
          | {:starting_life, subject_expr()}
          | {:count, subject_expr()}
          | {:sum_stat, :power | :toughness, subject_expr()}
          | {:max_stat, :power | :toughness, subject_expr()}
          | {:life_gained_this_turn, subject_expr()}
          | {:count_destroyed, {:var, atom()}, Predicate.t()}
          | {:count_moved, {:var, atom()}, Predicate.t(), zone_dest()}
          | {:divided, TargetSpec.slot_id()}
          | {:sum_life_lost, {:var, atom()}}
          | {:sum_excess_damage, {:var, atom()}}
          | {:sum_moved_stat, {:var, atom()}, :power | :toughness}
          | {:count_distinct, :mana_value | :name, subject_expr()}
          | :ability_resolution_count_this_turn
          | :triggering_damage_amount
          | :triggering_life_amount
          | :triggering_event_amount
          | {:lki_counter_count, :self, String.t()}
          | {:var_int, atom()}
          | {:spells_cast_before_this_turn, subject_expr() | :any_player, Predicate.t()}
          | :source_blocker_count
          | :convoked_count
          | :snow_mana_spent
          | {:count_card_types, :all_graveyards | :your_graveyard | :opponents_graveyards}

  @typedoc """
  Per-player predicate evaluated against a candidate player in
  `{:any_player_satisfies, scope, pcond}` and `{:players_matching, scope, pcond}`.
  """
  @type player_cond ::
          {:life_cmp, cmp_op(), non_neg_integer()}
          | {:player_counter_cmp, String.t(), cmp_op(), non_neg_integer()}
          | {:zone_count_cmp, :hand | :graveyard, cmp_op(), non_neg_integer()}
          | {:controls_count_cmp, Predicate.t(), cmp_op(), non_neg_integer()}
          | {:controls_more_than_controller, Predicate.t()}
          | :more_life_than_controller
          | :more_cards_in_hand_than_controller
          | :discarded_card_this_turn
          | :lost_life_this_turn
          | :dealt_damage_this_turn

  @typedoc """
  Boolean condition expression AST evaluated by `Preme.IR.Eval.eval_bool_checked/4`
  for intervening-if clauses, activation/static conditions, and `:if` branches.
  """
  @type cond_expr ::
          boolean()
          | {:paid_cost?, :kicker}
          | {:paid_cost?, :kicker, subject_expr()}
          | :was_cast
          | :was_cast_from_hand
          | :was_foretold?
          | {:mana_spent_to_cast, Preme.ManaCost.mana_type()}
          | {:cast_from_zone, :exile}
          | :is_suspended
          | {:cmp, cmp_op(), value_expr(), value_expr()}
          | {:and, [cond_expr()]}
          | {:or, [cond_expr()]}
          | {:not, cond_expr()}
          | {:attacked_this_turn, subject_expr()}
          | {:lost_life_this_turn, subject_expr()}
          | {:any_player_satisfies, :opponent | :any_player, player_cond()}
          | :permanent_left_under_your_control
          | :creature_died_this_turn
          | :any_opponent_has_no_cards_in_hand
          | :during_your_turn
          | :during_your_upkeep
          | :before_your_attackers
          | :came_under_control_since_last_upkeep
          | {:exists, subject_expr()}
          | {:matches, subject_expr(), Predicate.t()}
          | :evolve_larger
          | :not_renowned
          | {:lki_matches, subject_expr(), Predicate.t()}
          | {:targets_match, Predicate.t()}
          | {:moved_matches?, {:var, atom()}, Predicate.t(), :before | :after}
          | {:player_sacrificed?, {:var, atom()}, subject_expr()}

  @typedoc """
  Subject expression AST resolving to object and/or player references via
  `Preme.IR.Eval.resolve_refs/4` and its live/tracked wrappers.
  """
  @type subject_expr ::
          :self
          | :your_top_card
          | :grantor
          | :enchanted_object
          | :equipped_creature
          | :controller
          | :owner
          | :active_player
          | :each_player
          | :each_opponent
          | {:players_matching, :opponent | :any_player, player_cond()}
          | {:slot, TargetSpec.slot_id()}
          | :triggering_object
          | :triggering_player
          | {:controller_of, subject_expr()}
          | {:owner_of, subject_expr()}
          | {:objects_in,
             :battlefield
             | :your_graveyard
             | :opponents_graveyards
             | :all_graveyards
             | {:graveyard_of, subject_expr()}
             | :your_hand
             | :opponents_hands
             | {:hand_of, subject_expr()}
             | :exile
             | :battlefield_and_exile
             | :your_library
             | :stack
             | :command, Predicate.t()}
          | :sacrificed_cost_object
          | :convoking_creatures
          | {:var, atom()}
          | {:exclude_var, subject_expr(), {:var, atom()}}
          | {:created_tokens, {:var, atom()}}
          | {:tracked, non_neg_integer() | :all}
          | {:linked_exiled, :self}

  @typedoc "Mana production specification: a single type, chosen color, or typed quantity map."
  @type mana_spec ::
          mana_type() | {:chosen, :color} | %{optional(mana_type()) => pos_integer()}

  @typedoc "Built-in predefined token kind recognized by the rules engine (CR 111.10)."
  @type predefined_token ::
          :treasure
          | :food
          | :clue
          | :blood
          | :gold
          | :powerstone
          | :junk
          | :shard
          | :lander
          | :mutagen
          | :vibranium
          | :heartwood
          | :map
  @typedoc """
  Structured characteristics map for a non-predefined token created via
  `{:custom, spec, keywords}` (CR 111.3).
  """
  @type custom_token_spec :: %{
          required(:power) => integer() | nil,
          required(:toughness) => integer() | nil,
          required(:colors) => [ManaCost.card_color()],
          required(:types) => [CardDefinition.card_type()],
          required(:subtypes) => [String.t()],
          optional(:supertypes) => [CardDefinition.supertype()],
          optional(:name) => String.t() | nil,
          optional(:abilities) => [ability()]
        }
  @typedoc """
  Token blueprint operand for `:create_token`: a predefined token, a structured
  custom token spec with keywords, or a token copy of a referenced object
  (optionally with copy exceptions; CR 707.9).
  """
  @type token_spec ::
          {:predefined, predefined_token()}
          | {:custom, custom_token_spec(), [keyword_entry()]}
          | {:copy_of, subject_expr()}
          | {:copy_of, subject_expr(), map()}

  @typedoc "Single non-compound trigger event recognized by `Preme.Triggers`."
  @type base_trigger_event ::
          :enters_battlefield
          | :dies
          | :sacrificed
          | :sacrificed_batch
          | :investigate
          | :foretold
          | :state_trigger
          | :leaves_battlefield
          | :life_gained
          | :life_lost
          | :draws_card
          | :attacks
          | :attacks_alone
          | :blocks
          | :becomes_blocked
          | :blocks_creature
          | :becomes_blocked_by
          | {:attacks_with_count, pos_integer()}
          | Preme.IR.DamageTrigger.event()
          | :activates_nonmana_ability
          | :cast_spell
          | :becomes_targeted
          | :becomes_tapped
          | :becomes_untapped
          | :counters_put
          | :player_counters_added
          | :explores
          | :discards_card
          | :cycled
          | :turned_face_up
          | :became_plotted
          | :time_counter_removed
          | :last_time_counter_removed
          | {:step_begins,
             :upkeep | :draw | :beginning_of_combat | :end_of_combat | :end_step | :cleanup}
          | {:nth_card_drawn, pos_integer()}
  @typedoc "Trigger event matcher: a single `t:base_trigger_event/0` or a disjunction `{:any_of, events}`."
  @type trigger_event :: base_trigger_event() | {:any_of, [base_trigger_event()]}

  @typedoc "Trigger subject filter narrowing which object or player occurrence fires a trigger."
  @type trigger_filter :: :self | :controller | :opponent | :any | {:predicate, Predicate.t()}

  @typedoc """
  Self-contained effect payload for a delayed, reflexive, or tracked-mana
  triggered ability (CR 603.7, CR 603.12).
  """
  @type delayed_body :: %{
          required(:effect) => t(),
          optional(:targets) => [TargetSpec.t()],
          optional(:text) => String.t() | nil
        }

  @typedoc "Event matcher for a replacement or prevention effect (CR 614, CR 615)."
  @type replacement_pattern ::
          {:damage, map()}
          | {:gain_life, :you}
          | {:create_tokens, :you}
          | {:put_counters, Predicate.t()}
          | {:put_counters_by, :you | :opponent, :permanent_or_player | Predicate.t(),
             :any | String.t()}
          | {:zone_move, map()}
          | {:discard, map()}
          | {:enters, Predicate.t()}
          | {:explore, Predicate.t()}
          | :destroy

  @typedoc "Event transformation applied when a `t:replacement_pattern/0` matches."
  @type replacement_modification ::
          {:multiply_amount, pos_integer()}
          | {:add_amount, pos_integer()}
          | :prevent
          | {:prevent_up_to, pos_integer()}
          | {:prevent_amount, pos_integer()}
          | :halve_floor
          | :regenerate
          | {:redirect, :exile}
          | {:redirect, :battlefield, %{controller: :owner}}
          | {:redirect, :owner_library,
             %{optional(:reveal?) => boolean(), optional(:shuffle?) => boolean()}}
          | [entry_part(), ...]

  @typedoc """
  Primitive effect instruction executed by `Preme.Effects.VM` (plus internal
  runtime trigger ops such as `:madness_trigger` and `:suspend_cast_trigger`).
  """
  @type atomic_op ::
          {:add_mana, mana_spec(), value_expr()}
          | {:add_mana, mana_spec(), value_expr(), map()}
          | {:add_mana_choice, [mana_type()], value_expr()}
          | {:add_mana_choice, [mana_type()], value_expr(), map()}
          | {:add_mana_tracked, %{optional(mana_type()) => pos_integer()}, value_expr(),
             %{filter: Predicate.t(), body: delayed_body()}}
          | {:change_life, :gain | :lose, subject_expr(), value_expr()}
          | {:deal_damage, subject_expr(), value_expr()}
          | {:deal_damage_batch, [{subject_expr(), value_expr()}]}
          | {:deal_damage_from, subject_expr(), subject_expr(), value_expr()}
          | {:fight, subject_expr(), subject_expr()}
          | {:draw_cards, subject_expr(), value_expr()}
          | {:discard_cards, subject_expr(), value_expr()}
          | {:discard_cards_random, subject_expr(), value_expr()}
          | {:discard_hand, subject_expr()}
          | {:reveal_hand, subject_expr()}
          | {:choose_exile_from_hand_and_plot, subject_expr(), Predicate.t(), map()}
          | {:move_random_card, :your_graveyard, Predicate.t(), :hand, value_expr()}
          | {:explore, subject_expr(), value_expr()}
          | {:cumulative_upkeep, :self, [cost_element()]}
          | {:mobilize, pos_integer()}
          | {:myriad}
          | {:encore_create_tokens}
          | {:put_self_onto_bf_tapped_and_attacking}
          | {:mill, subject_expr(), value_expr()}
          | {:scry, subject_expr(), value_expr()}
          | {:surveil, subject_expr(), value_expr()}
          | {:search_library, subject_expr(), Predicate.t(), map()}
          | {:look_top_and_pick, subject_expr(), value_expr(), Predicate.t(), map()}
          | {:look_top_and_pile_split, subject_expr(), subject_expr(), value_expr(), map()}
          | {:create_token, subject_expr(), token_spec(), value_expr()}
          | {:create_token, subject_expr(), token_spec(), value_expr(), map()}
          | {:investigate, subject_expr(), value_expr()}
          | {:unearth_return, :self}
          | {:create_emblem, subject_expr(), map()}
          | {:become_renowned, :self}
          | {:move_counter, subject_expr(), subject_expr(), String.t()}
          | {:modify_counters, :add | :remove, subject_expr(), String.t(), value_expr()}
          | {:modify_player_counters, :add | :remove, subject_expr(), String.t(), value_expr()}
          | {:remove_counter_if_you_do, subject_expr(), String.t(), pos_integer(), t()}
          | {:double_counters, subject_expr(), String.t() | :each}
          | {:attach_self, subject_expr()}
          | {:attach, subject_expr(), subject_expr()}
          | {:destroy, subject_expr()}
          | {:destroy, subject_expr(), map()}
          | {:regenerate, subject_expr()}
          | {:sacrifice, subject_expr()}
          | {:sacrifice_by, subject_expr(), subject_expr()}
          | {:sacrifice_by_controller, subject_expr()}
          | {:choose_and_sacrifice, subject_expr(), Predicate.t(), value_expr()}
          | {:choose_keep_per_type_and_sacrifice, subject_expr()}
          | {:choose_keep_per_type_and_sacrifice, subject_expr(), [CardDefinition.card_type()]}
          | {:choose_and_move, subject_expr(), :your_graveyard | :your_hand | :battlefield,
             Predicate.t(), zone_dest(), map()}
          | {:reveal_until_and_move, subject_expr(), Predicate.t(),
             :graveyard
             | %{match_dest: :hand | :graveyard, rest_dest: :bottom_random | :graveyard}}
          | {:exile_top, subject_expr(), value_expr() | :all}
          | {:exile_and_suspend, subject_expr(), pos_integer()}
          | {:counter_and_suspend, subject_expr(), pos_integer()}
          | {:living_swap, CardDefinition.card_type()}
          | {:manifest, subject_expr(), {:library_top, value_expr()} | :hand, map()}
          | {:manifest_dread, subject_expr(), map()}
          | {:cloak, subject_expr(), {:library_top, value_expr()} | :hand}
          | {:exile_until, subject_expr(), {:leaves_battlefield, :self}}
          | {:grant_play_permission, subject_expr(), subject_expr(), map()}
          | {:win_game, subject_expr()}
          | {:lose_game, subject_expr()}
          | {:cast_from_objects, subject_expr(), subject_expr(), map()}
          | {:may_pay_cost, subject_expr(), [cost_element()],
             {:reflexive_trigger, delayed_body()}
             | %{
                 optional(:if_paid) => t(),
                 optional(:if_not_paid) => t(),
                 optional(:bind_players?) => boolean(),
                 optional(:bind_x?) => boolean()
               }}
          | {:unless_player_acts, subject_expr(), map(), [map()]}
          | {:queue_reflexive_trigger, delayed_body()}
          | {:retarget, subject_expr(), :change_all}
          | {:double_power, subject_expr(), duration()}
          | {:choose_color_and_grant_protection, subject_expr(), duration()}
          | {:add_extra_phase, :combat, :after_current}
          | {:move_zone, subject_expr(), zone_dest(), map()}
          | {:counter_stack_object, subject_expr()}
          | {:counter_unless_pays, subject_expr(), [cost_element()], subject_expr()}
          | {:copy_spell, :triggering_object,
             %{optional(:count) => value_expr(), optional(:new_targets?) => boolean()}}
          | {:phase_out, subject_expr()}
          | {:tap_mana_lands, subject_expr()}
          | {:lose_unspent_mana, subject_expr()}
          | {:tap, subject_expr()}
          | {:untap, subject_expr()}
          | {:skip_next_untap, subject_expr(), :controllers_next | :your_next}
          | {:skip_next_untap_mass, subject_expr(), :your_next}
          | {:skip_next_untap_mass_player, {Predicate.t(), subject_expr()}}
          | :end_turn
          | {:reveal_hand_and_choose_exile, subject_expr(), subject_expr(), Predicate.t()}
          | {:reveal_hand_and_choose_discard, subject_expr(), subject_expr(), Predicate.t()}
          | {:shuffle_zone_into_library, subject_expr(), :your_graveyard | :your_hand}
          | {:choose_and_untap, subject_expr(), Predicate.t(), {:up_to, pos_integer()}}
          | {:create_delayed_trigger,
             %{
               required(:event) =>
                 :cast_spell
                 | :dies
                 | {:step_begins, :upkeep | :end_of_combat | :end_step | :cleanup},
               optional(:filter) => Predicate.t() | :any | :you | :controller | :opponent,
               optional(:tracked_var) => atom(),
               optional(:tracked_source) => :triggering_move,
               optional(:tracked_subject) => subject_expr(),
               optional(:tracked_zone) => atom(),
               optional(:min_turn_offset) => pos_integer(),
               required(:body) => delayed_body(),
               optional(:once?) => boolean(),
               optional(:expires) => :end_of_turn | :never
             }}
          | {:register_effect, :continuous,
             %{
               duration: duration(),
               filter: {:player, :you | :opponents | :all},
               modifications: [modification()]
             }}
          | {:register_effect, :continuous,
             %{
               duration: duration(),
               target: subject_expr(),
               modifications: [modification()]
             }}
          | {:register_effect, :continuous,
             %{
               duration: duration(),
               unclaimed_next_spell_filter: Predicate.t(),
               modifications: [modification()]
             }}
          | {:cascade, subject_expr()}
          | {:backup_resolve, pos_integer(), subject_expr()}
          | {:proliferate}
          | {:station_add_charge_counters}
          | {:madness_trigger, non_neg_integer(), non_neg_integer(),
             [cost_element()] | map() | nil}
          | {:suspend_cast_trigger, :self}
          | {:register_effect, :replacement,
             %{
               duration: duration(),
               affected: subject_expr() | :global,
               kind: :replacement | :prevention,
               pattern: replacement_pattern(),
               modification: replacement_modification()
             }}
          | {:register_effect, :prevention,
             %{
               required(:duration) => duration(),
               required(:combat) => :any | boolean(),
               required(:amount) => value_expr() | {:divided, atom()},
               optional(:to) => subject_expr(),
               optional(:from) => subject_expr()
             }}

  @typedoc """
  Control-flow and lexical-binding combinator wrapping child `t:t/0` effect
  trees (`:seq`, `:if`, `:may`, `:let`, `:let_objects`, `:let_int`).
  """
  @type combinator_op ::
          {:seq, [t()]}
          | {:if, cond_expr(), t(), t()}
          | {:may, subject_expr(), t()}
          | {:let, atom(), t(), t()}
          | {:let_objects, atom(), subject_expr(), t()}
          | {:let_int, atom(), value_expr(), t()}

  @typedoc "Any effect AST node (`nil` represents an empty no-op branch such as an omitted else)."
  @type t :: nil | atomic_op() | combinator_op()

  @typedoc """
  Single component of an activation, ward, additional, alternative, or optional
  payment cost list (CR 118).
  """
  @type cost_element ::
          :tap
          | {:mana, ManaCost.normalized() | :chosen_x}
          | {:sacrifice, :self}
          | {:sacrifice, Predicate.t(), pos_integer()}
          | {:discard, :self}
          | :discard_hand
          | {:discard, Predicate.t(), pos_integer()}
          | {:discard_random, Predicate.t(), pos_integer()}
          | {:return_to_hand, Predicate.t(), pos_integer()}
          | {:exile_from_graveyard, Predicate.t(), pos_integer()}
          | {:exile_permanent, Predicate.t(), pos_integer()}
          | {:add_counters_other, Predicate.t(), String.t(), pos_integer()}
          | {:reveal_from_hand, Predicate.t(), pos_integer()}
          | {:exile, :self}
          | {:exile_from_graveyard, :self}
          | {:return_to_hand, :self}
          | {:tap_object, :grantor}
          | {:tap_objects, Predicate.t(), pos_integer()}
          | {:tap_creatures_total_power, pos_integer()}
          | {:remove_counters, :self, String.t(), pos_integer()}
          | {:add_counters, :self, String.t(), pos_integer()}
          | {:remove_counters_among, Predicate.t(), :any | String.t(), pos_integer()}
          | {:loyalty, integer()}
          | {:pay_life, pos_integer()}
          | {:pay_energy, pos_integer()}
          | :reveal_self_from_hand
          | {:return_unblocked_attacker, pos_integer()}
          | :unpayable

  @typedoc "Atomic modification applied as a permanent enters the battlefield (CR 614.1c)."
  @type entry_part ::
          :tapped
          | {:choose, :creature_type | :color}
          | {:grant, :haste}
          | {:counters, String.t() | :sunburst,
             value_expr() | :colors_spent | {:bloodthirst, pos_integer() | :x}}

  @typedoc "Optional player decision offered during a self-entry replacement effect."
  @type entry_decision ::
          :riot
          | :unleash
          | {:pay_life, pos_integer()}
          | {:reveal, Predicate.t(), Predicate.t() | nil}
          | {:return, Predicate.t()}

  @typedoc """
  Self-replacement transform attached to `:enters_battlefield` or
  `:turned_face_up` `:replacement` abilities (CR 614.1c–d).
  """
  @type replacement_transform ::
          [entry_part(), ...]
          | {:optional, entry_decision(), [entry_part()], [entry_part()]}
          | {:enters_with_counters, String.t(), value_expr()}
          | {:devour, pos_integer()}
          | {:look_hand_and_choose_name, Predicate.t()}
          | {:enter_as_copy, Predicate.t(), map(), cond_expr() | nil}

  @typedoc """
  Compiled card or token ability map, discriminated by `:kind` (`:keyword`,
  `:activated`, `:triggered`, `:spell`, `:static`, `:static_group`, `:enchant`,
  `:replacement`, `:prevention`, cast/cost keyword abilities, `:opening_hand`,
  and `:deck_rule`).
  """
  @type ability ::
          %{
            required(:id) => term(),
            required(:line) => pos_integer(),
            required(:kind) => :keyword,
            required(:keywords) => [keyword_entry()]
          }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :activated,
              required(:cost) => [cost_element()],
              required(:effect) => t(),
              optional(:text) => String.t(),
              optional(:targets) => [TargetSpec.t()],
              optional(:source_zones) => [atom()],
              optional(:source) => atom(),
              optional(:timing) => :sorcery | :instant,
              optional(:activation_condition) => cond_expr() | nil,
              optional(:max_per_turn) => pos_integer(),
              optional(:max_per_object) => pos_integer()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :triggered,
              required(:event) => trigger_event(),
              required(:filter) => trigger_filter(),
              optional(:effect) => t(),
              optional(:modes) => [ModeSpec.t()],
              optional(:mode_count) => ModeSpec.mode_count(),
              optional(:allow_repeat_modes?) => boolean(),
              optional(:text) => String.t(),
              optional(:condition) => cond_expr() | nil,
              optional(:trigger_condition) => cond_expr() | nil,
              optional(:other_filter) => Predicate.t(),
              optional(:sacrificer) => :controller | :opponent | :any,
              optional(:targets) => [TargetSpec.t()],
              optional(:source_zones) => [atom()]
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :spell,
              optional(:effect) => t(),
              optional(:modes) => [ModeSpec.t()],
              optional(:mode_count) => ModeSpec.mode_count(),
              optional(:allow_repeat_modes?) => boolean(),
              optional(:targets) => [TargetSpec.t()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :static,
              required(:filter) => Predicate.t() | {:player, :you | :opponents | :all},
              required(:modifications) => [modification()],
              optional(:condition) => cond_expr() | nil,
              optional(:source_zones) => [atom()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :static_group,
              required(:statics) => [map()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :enchant,
              required(:filter) => Predicate.t(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :kicker,
              required(:cost) => ManaCost.normalized(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :replacement,
              required(:event) => :enters_battlefield | :turned_face_up,
              required(:applies_to) => :self,
              required(:replace_with) => replacement_transform(),
              optional(:condition) => cond_expr() | nil,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :buyback,
              required(:cost) => [cost_element()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :dash,
              required(:cost) => ManaCost.normalized(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :morph,
              required(:cost) => [cost_element()],
              optional(:megamorph?) => boolean(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :disguise,
              required(:cost) => [cost_element()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :madness,
              required(:cost) => [cost_element()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :suspend,
              required(:count) => pos_integer() | :x_nonzero,
              required(:cost) => ManaCost.normalized(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :foretell,
              required(:cost) =>
                ManaCost.normalized()
                | {:card_mana_cost_reduced, ManaCost.normalized()}
                | :unpayable,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :plot,
              required(:cost) => ManaCost.normalized(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :flashback,
              required(:cost) => [cost_element()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :bestow,
              required(:cost) => [cost_element()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :cost_reduction,
              optional(:mana) => ManaCost.normalized(),
              optional(:amount) => value_expr(),
              optional(:condition) => cond_expr() | nil,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :additional_cost,
              optional(:cost) => [cost_element()],
              optional(:choice) => [map()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :alternative_cost,
              required(:cost) => [cost_element()],
              optional(:condition) => cond_expr() | nil,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :conditional_flash_cost,
              required(:cost) => ManaCost.normalized(),
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :cast_restriction,
              required(:condition) => :attacked_this_step,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :conditional_flash_sacrifice,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :replacement | :prevention,
              required(:pattern) => replacement_pattern(),
              required(:modification) => replacement_modification(),
              optional(:source_zones) => [atom()],
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :opening_hand,
              required(:action) => :begin_on_battlefield,
              optional(:text) => String.t()
            }
          | %{
              required(:id) => term(),
              required(:line) => pos_integer(),
              required(:kind) => :deck_rule,
              required(:rule) => deck_rule(),
              optional(:text) => String.t()
            }

  @typedoc "Deck-construction copy-limit rule overriding the default four-copy limit (CR 100.2a)."
  @type deck_rule ::
          {:any_number_in_deck, String.t()} | {:max_in_deck, String.t(), pos_integer()}

  @doc """
  Returns all directly reachable `t:atomic_op/0` nodes inside `effect` within
  the enclosing ability scope.

  Flattens control-flow combinators (`:seq`, `:if`, `:may`, `:let`,
  `:let_objects`, `:let_int`) and includes both the outer op and inline
  continuation branches of `:may_pay_cost` (when given an `if_paid` /
  `if_not_paid` branch map) and `:remove_counter_if_you_do`. Nested ability
  bodies (such as reflexive or delayed triggers) are not traversed.

  Used by `Preme.Characteristics` (mana-ability classification; CR 605.1a),
  `Preme.LegalActions`, and `Preme.Templates.DryRun`.
  """
  @spec reachable_ops(t()) :: [atomic_op()]
  def reachable_ops(nil), do: []
  def reachable_ops({:seq, ops}) when is_list(ops), do: Enum.flat_map(ops, &reachable_ops/1)

  def reachable_ops({:if, _cond, then_op, else_op}),
    do: reachable_ops(then_op) ++ reachable_ops(else_op)

  def reachable_ops({:may, _subj, inner}), do: reachable_ops(inner)

  def reachable_ops({:let, _var, producer, body}),
    do: reachable_ops(producer) ++ reachable_ops(body)

  def reachable_ops({:let_objects, _var, _subj, body}), do: reachable_ops(body)
  def reachable_ops({:let_int, _var, _expr, body}), do: reachable_ops(body)

  def reachable_ops({:may_pay_cost, _subj, _costs, %{if_paid: p, if_not_paid: np}} = op),
    do: [op] ++ reachable_ops(p) ++ reachable_ops(np)

  def reachable_ops({:may_pay_cost, _subj, _costs, %{if_paid: p}} = op),
    do: [op] ++ reachable_ops(p)

  def reachable_ops({:may_pay_cost, _subj, _costs, %{if_not_paid: np}} = op),
    do: [op] ++ reachable_ops(np)

  def reachable_ops({:remove_counter_if_you_do, _subj, _kind, _n, body} = op),
    do: [op] ++ reachable_ops(body)

  def reachable_ops(:end_turn), do: [:end_turn]
  def reachable_ops(op) when is_tuple(op), do: [op]
  def reachable_ops(_), do: []
end
