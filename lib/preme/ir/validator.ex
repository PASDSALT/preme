defmodule Preme.IR.Validator do
  @moduledoc """
  Total structural validator for canonical PREME IR ASTs.

  Enforces a closed IR with zero silent no-ops and no arbitrary code-execution
  escape hatches: every unknown constructor, malformed option map,
  domain-mismatched subject, undeclared target slot, invalid mana/counter/zone
  tag, non-positive literal count, or out-of-scope referent is rejected with
  `{:error, reason}`.

  ## Validated categories

  - **Abilities** (`validate_ability/2`) — `:activated` (effect or modal,
    including keyword-flagged activations), `:keyword`, `:triggered` (effect,
    modal, multi-event `{:any_of, _}`, and `:state_trigger`), `:spell` (effect
    or modal), `:static` (object- or player-scoped), `:static_group`,
    `:enchant`, `:kicker`, `:conditional_flash_cost`,
    `:conditional_flash_sacrifice`, `:cast_restriction`, `:flashback`,
    `:bestow`, `:buyback`, `:dash`, `:morph`, `:disguise`, `:madness`,
    `:suspend`, `:foretell`, `:plot`, `:cost_reduction`, `:additional_cost`
    (single cost or multi-option choice), `:alternative_cost`,
    `:cast_permission`, `:replacement` (self-ETB, self-turned-face-up, and
    CR 614 static patterns), `:prevention` (CR 615), `:opening_hand`,
    `:deck_rule`, and `:station_striation`.
  - **Predicates and targets** (`validate_predicate/2`, `validate_target_spec/1`,
    `validate_target_specs/1`, `validate_spell_target_budget/1`) — contextual
    predicate modes (`:plain`, `:target_spec`, `:battlefield_objects`,
    `:graveyard_objects`, `:trigger_filter`, `:cost_modifier`), positional slot
    bounds, unique slot IDs, ordered cross-slot references, and per-face worst-case
    positional slot budgets across `:spell` abilities.
  - **Continuous modifications and layers** (`validate_modification/1`) —
    Layers 2 through 7 (control, name, types/subtypes, colors, ability
    removal/grants/protection, and power/toughness), `{:rule, _}` rule
    modifications, and `{:player, _}` player keyword grants. Layer 1 copy
    modifications are rejected (copy effects are validated as `:enter_as_copy`
    replacement transforms or `:copy_of` token specs).
  - **Keywords and costs** (`validate_keyword/1`, `validate_cost_list/1`,
    `validate_cost_element/1`, `validate_spell_cost_list/1`,
    `validate_ward_cost_list/1`, `validate_optional_cost_list/2`) — bare and
    parameterized keywords, activated/spell/ward/optional/cycling/turn-face-up
    costs, duplicate-cost checks via `Preme.CostLimits`, and face-up restrictions
    via `Preme.TurnFaceUpCost`.
  - **Effects, subjects, values, and conditions** (`validate_effect/3`,
    `validate_subject_expr/4`, `validate_player_subject_expr/4`,
    `validate_object_subject_expr/4`, `validate_value_expr/4`,
    `validate_cond_expr/4`, `validate_reflexive_body/2`) — scope classification
    via `Preme.IR.EffectScope`, lexical variable kinds (`:events`, `:objects`,
    `:int`), delayed-trigger tracked scopes, `:divided` alignment, player-only
    controller slot references, and trigger/grantor referent checks via
    `Preme.IR.TriggerReferences`.

  ## Manifest introspection

  Uses `Preme.Templates.ClauseRecorder` and exports `manifest_tables/0` and
  `supported_keywords/0` so `Preme.Templates.Manifest` and
  `Preme.Templates.ManifestGaps` can cross-check validator vocabularies against
  template loading and slot parsing tables.
  """

  # Lexical variables have atom names. The delayed scope must never alias one.
  @tracked_scope {__MODULE__, :tracked}

  alias Preme.Characteristics
  alias Preme.IR.TriggerReferences
  alias Preme.ModeSpec
  alias Preme.TargetSpec

  import Preme.IR.Validation, only: [validate_list: 2]

  import Preme.IR.TriggerReferences,
    only: [
      trigger_event_refs: 1,
      target_spec_can_match_player?: 1,
      triggered_cond_refs: 3,
      triggered_eff_refs: 2,
      validate_trigger_referents: 3
    ]

  use Preme.Templates.ClauseRecorder,
    include: [TriggerReferences],
    prefixes: ["do_validate_", "validate_"]

  @mana_types Preme.ManaTypes.types()
  @card_colors Preme.ManaTypes.colors()
  @card_types [
    :artifact,
    :battle,
    :creature,
    :enchantment,
    :instant,
    :kindred,
    :land,
    :planeswalker,
    :sorcery
  ]
  @supertypes [:basic, :legendary, :snow, :world, :ongoing]
  @cmp_ops [:eq, :neq, :lt, :lte, :gt, :gte]
  @singular_player_subject_atoms [
    :controller,
    :owner,
    :active_player,
    :triggering_player
  ]
  @player_subject_atoms [
    :controller,
    :owner,
    :active_player,
    :each_player,
    :each_opponent,
    :triggering_player
  ]
  @object_subject_atoms [
    :your_top_card,
    :self,
    :grantor,
    :enchanted_object,
    :equipped_creature,
    :triggering_object,
    :sacrificed_cost_object,
    :convoking_creatures
  ]
  @valid_source_zones [:battlefield, :hand, :graveyard, :exile, :stack, :library, :command]
  @step_trigger_steps [:upkeep, :draw, :beginning_of_combat, :end_step]
  @predefined_tokens [
    :treasure,
    :food,
    :clue,
    :blood,
    :gold,
    :powerstone,
    :junk,
    :shard,
    :lander,
    :mutagen,
    :vibranium,
    :heartwood,
    :map
  ]
  @counter_kinds [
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
  ]
  @zone_dests [:hand, :graveyard, :exile, :battlefield, :library]
  # `:permanent`: no stated duration (CR 611.2a); the effect ends when its locked
  # objects leave (CR 611.2c, 400.7).
  @durations [:until_end_of_turn, :until_end_of_your_next_turn, :permanent]
  @rule_modifications [
    :cant_attack,
    :cant_block,
    :cant_attack_alone,
    :cant_block_alone,
    :must_attack,
    :max_one_blocker,
    :defender_requires_island,
    :must_be_blocked,
    :cant_lose,
    :cant_win,
    :cant_be_countered,
    :cant_gain_life,
    :doesnt_untap_in_untap_step,
    :cant_be_regenerated,
    :can_block_shadow_as_shadow,
    :can_block_shadow_ignore,
    :block_any_number
  ]

  @predicate_atoms [
    :any,
    :any_target,
    :self,
    :other,
    :attached,
    :permanent,
    :permanent_card,
    :nonland_permanent,
    :suspended_card,
    :spell,
    :activated_ability,
    :triggered_ability,
    :cast_spell,
    :cast_from_own_hand,
    :creature_spell,
    :noncreature_spell,
    :stack_object,
    :tapped,
    :player,
    :opponent,
    :controller,
    :token,
    :nontoken,
    :card,
    :attacking_or_blocking,
    :attacking,
    :face_down,
    :has_adventure
  ]

  @keyword_atoms [
    :flying,
    :reach,
    :trample,
    :vigilance,
    :lifelink,
    :deathtouch,
    :haste,
    :menace,
    :defender,
    :indestructible,
    :umbra_armor,
    :flash,
    :first_strike,
    :double_strike,
    :hexproof,
    :prowess,
    :changeling,
    :devoid,
    :plainswalk,
    :islandwalk,
    :swampwalk,
    :mountainwalk,
    :forestwalk,
    :artifact_landwalk,
    :nonbasic_landwalk,
    :legendary_landwalk,
    :snow_forestwalk,
    :snow_swampwalk,
    :fear,
    :shadow,
    :evolve,
    :mentor,
    :battle_cry,
    :enlist,
    :sunburst,
    :ravenous,
    :myriad,
    :living_weapon,
    :for_mirrodin,
    :exalted,
    :cascade,
    :storm,
    :conspire,
    :shroud,
    :horsemanship,
    :flanking,
    :rebound,
    :wither,
    :infect,
    :persist,
    :undying,
    :intimidate,
    :skulk,
    :unleash,
    :riot,
    :convoke,
    :improvise,
    :delve,
    :split_second,
    :fuse,
    :retrace,
    :jump_start,
    :aftermath
  ]

  @landwalk_keywords [
    :plainswalk,
    :islandwalk,
    :swampwalk,
    :mountainwalk,
    :forestwalk,
    :artifact_landwalk,
    :nonbasic_landwalk,
    :legendary_landwalk,
    :snow_forestwalk,
    :snow_swampwalk
  ]

  @doc """
  Returns the closed list of bare keyword atoms accepted by `validate_keyword/1`.

  Parameterized keywords (such as `{:ward, costs}`, `{:crew, n}`, and
  `{:protection, quality}`) are validated as tuples rather than appearing in
  this list.
  """
  @spec supported_keywords() :: [atom()]
  def supported_keywords, do: @keyword_atoms

  @grantable_permanent_ability_kinds [
    :activated,
    :triggered,
    :static,
    :static_group,
    :keyword,
    :replacement,
    :prevention
  ]

  @doc """
  Returns a map of the closed vocabulary tables defined in this module.

  Consumed by `Preme.Templates.Manifest` and `Preme.Templates.ManifestGaps` to
  detect vocabulary drift against `Preme.Templates.Loader` and
  `Preme.Templates.Slots`.
  """
  @spec manifest_tables() :: map()
  def manifest_tables do
    %{
      mana_types: @mana_types,
      card_colors: @card_colors,
      card_types: @card_types,
      supertypes: @supertypes,
      cmp_ops: @cmp_ops,
      singular_player_subject_atoms: @singular_player_subject_atoms,
      player_subject_atoms: @player_subject_atoms,
      object_subject_atoms: @object_subject_atoms,
      valid_source_zones: @valid_source_zones,
      step_trigger_steps: @step_trigger_steps,
      predefined_tokens: @predefined_tokens,
      counter_kinds: @counter_kinds,
      zone_dests: @zone_dests,
      durations: @durations,
      rule_modifications: @rule_modifications,
      predicate_atoms: @predicate_atoms,
      keyword_atoms: @keyword_atoms,
      grantable_permanent_ability_kinds: @grantable_permanent_ability_kinds
    }
  end

  # --- Ability validation ---

  @doc """
  Validates a compiled ability map.

  Accepts every supported ability `:kind`: `:activated`, `:keyword`,
  `:triggered` (effect or modal), `:spell` (effect or modal), `:static`
  (object- or player-scoped), `:static_group`, `:enchant`, `:kicker`,
  `:conditional_flash_cost`, `:conditional_flash_sacrifice`, `:cast_restriction`,
  `:flashback`, `:bestow`, `:buyback`, `:dash`, `:morph`, `:disguise`,
  `:madness`, `:suspend`, `:foretell`, `:plot`, `:cost_reduction`,
  `:additional_cost`, `:alternative_cost`, `:cast_permission`, `:replacement`,
  `:prevention`, `:opening_hand`, `:deck_rule`, and `:station_striation`.

  ## Options

  - `:allow_grantor?` (`boolean()`, default `false`) — permits `:grantor`
    object and cost references inside abilities granted by another permanent
    (for example, via `{:layer6, {:grant_ability, ability}}`).

  Returns `:ok` or `{:error, reason}`.
  """
  @spec validate_ability(term(), keyword()) :: :ok | {:error, term()}
  def validate_ability(ab, opts \\ []) do
    do_validate_ability(ab, Keyword.get(opts, :allow_grantor?, false))
  end

  defp do_validate_ability(%{kind: :activated, cost: _cost, effect: _effect} = ab, allow_grantor?) do
    validate_activated_ability(ab, allow_grantor?)
  end

  @no_trigger_refs TriggerReferences.none()

  defp do_validate_ability(%{kind: :keyword, keywords: kws} = ab, allow_grantor?)
       when is_list(kws) do
    cond do
      kws == [] ->
        {:error, {:empty_keyword_list, ab}}

      List.improper?(kws) ->
        {:error, {:improper_keyword_list, ab}}

      true ->
        refs = Map.put(@no_trigger_refs, :allow_grantor?, allow_grantor?)

        with :ok <- validate_list(kws, &validate_keyword/1) do
          validate_trigger_referents(kws, refs, ab)
        end
    end
  end

  defp do_validate_ability(
         %{kind: :triggered, event: event, filter: filter, modes: modes} = ab,
         allow_grantor?
       )
       when is_list(modes) and modes != [] do
    source_zones = Map.get(ab, :source_zones, [:battlefield])
    condition = Map.get(ab, :condition)
    trigger_condition = Map.get(ab, :trigger_condition)

    with :ok <- validate_trigger_event(event),
         cond_refs = triggered_cond_refs(event, filter, allow_grantor?),
         :ok <- validate_trigger_filter(filter, ab),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, ab),
         :ok <- validate_trigger_event_filter_compat(event, filter),
         :ok <- validate_triggered_shared_opts(ab, event),
         :ok <- validate_triggered_mode_opts(ab, event),
         :ok <- validate_cond_expr(trigger_condition, ab),
         :ok <- validate_trigger_referents(trigger_condition, cond_refs, ab),
         :ok <- validate_cond_expr(condition, ab),
         :ok <- validate_trigger_referents(condition, cond_refs, ab),
         :ok <- validate_modes(modes, Map.get(ab, :mode_count), cond_refs, ab) do
      validate_source_zones(source_zones)
    end
  end

  defp do_validate_ability(
         %{kind: :triggered, event: event, filter: filter, effect: effect} = ab,
         allow_grantor?
       ) do
    targets = Map.get(ab, :targets, [])
    source_zones = Map.get(ab, :source_zones, [:battlefield])
    condition = Map.get(ab, :condition)
    trigger_condition = Map.get(ab, :trigger_condition)

    with :ok <- validate_trigger_event(event),
         cond_refs = triggered_cond_refs(event, filter, allow_grantor?),
         :ok <- validate_trigger_filter(filter, ab),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, ab),
         :ok <- validate_trigger_event_filter_compat(event, filter),
         :ok <- validate_triggered_shared_opts(ab, event),
         :ok <- validate_triggered_effect_opts(ab, event),
         :ok <- validate_cond_expr(trigger_condition, ab, MapSet.new()),
         :ok <- validate_trigger_referents(trigger_condition, cond_refs, ab),
         :ok <- validate_cond_expr(condition, ab, MapSet.new()),
         :ok <- validate_trigger_referents(condition, cond_refs, ab),
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, cond_refs, ab),
         :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, ab),
         :ok <- validate_controller_slot_refs(effect, targets, ab),
         :ok <- validate_trigger_referents(effect, triggered_eff_refs(cond_refs, targets), ab) do
      validate_source_zones(source_zones)
    end
  end

  defp do_validate_ability(%{kind: :spell, modes: modes} = ab, _allow_grantor?)
       when is_list(modes) and modes != [] do
    spell_refs = Map.put(@no_trigger_refs, :allow_sacrificed_cost_object?, true)
    validate_modes(modes, Map.get(ab, :mode_count), spell_refs, ab)
  end

  defp do_validate_ability(%{kind: :spell, effect: effect} = ab, _allow_grantor?) do
    targets = Map.get(ab, :targets, [])
    spell_refs = Map.put(@no_trigger_refs, :allow_sacrificed_cost_object?, true)

    with :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, @no_trigger_refs, ab),
         :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, ab),
         :ok <- validate_controller_slot_refs(effect, targets, ab) do
      validate_trigger_referents(effect, spell_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :static_group, statics: statics} = ab, allow_grantor?)
       when is_list(statics) and statics != [] do
    if List.improper?(statics) do
      {:error, {:invalid_static_group, ab}}
    else
      validate_list(statics, fn
        %{kind: :static} = s -> validate_ability(s, allow_grantor?: allow_grantor?)
        other -> {:error, {:invalid_static_group_member, other, ab}}
      end)
    end
  end

  # CR 613.10 / CR 613.11: A static ability scoped to players
  # (`{:player, :you | :opponents | :all}`) carries only player-scoped
  # modifications (`{:player, _}` grants or player-scoped `{:rule, _}` statics).
  defp do_validate_ability(
         %{kind: :static, filter: {:player, who}, modifications: mods} = ab,
         allow_grantor?
       ) do
    condition = Map.get(ab, :condition)
    source_zones = Map.get(ab, :source_zones, [:battlefield])
    refs = Map.put(@no_trigger_refs, :allow_grantor?, allow_grantor?)

    with true <-
           who in [:you, :opponents, :all] || {:error, {:invalid_player_static_filter, who, ab}},
         true <-
           (proper_list?(mods) and mods != [] and Enum.all?(mods, &player_scoped_mod?/1)) ||
             {:error, {:player_static_requires_player_modifications, ab}},
         :ok <- validate_modifications(mods, ab, :static, MapSet.new()),
         :ok <- validate_trigger_referents(mods, refs, ab),
         :ok <- validate_cond_expr(condition, ab),
         :ok <- validate_trigger_referents(condition, refs, ab) do
      validate_source_zones(source_zones)
    end
  end

  defp do_validate_ability(
         %{kind: :static, filter: filter, modifications: mods} = ab,
         allow_grantor?
       ) do
    condition = Map.get(ab, :condition)
    source_zones = Map.get(ab, :source_zones, [:battlefield])
    refs = Map.put(@no_trigger_refs, :allow_grantor?, allow_grantor?)

    with :ok <- validate_predicate(filter),
         :ok <- validate_trigger_referents(filter, refs, ab),
         true <-
           (proper_list?(mods) and not Enum.any?(mods, &player_scoped_mod?/1)) ||
             {:error, {:object_static_forbids_player_modifications, ab}},
         :ok <- validate_modifications(mods, ab, :static, MapSet.new()),
         :ok <- validate_trigger_referents(mods, refs, ab),
         :ok <- validate_cond_expr(condition, ab),
         :ok <- validate_trigger_referents(condition, refs, ab) do
      validate_source_zones(source_zones)
    end
  end

  defp do_validate_ability(%{kind: :enchant, filter: filter} = ab, _allow_grantor?) do
    with :ok <- validate_predicate(filter) do
      validate_trigger_referents(filter, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :kicker, cost: cost}, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp do_validate_ability(%{kind: :conditional_flash_cost, cost: cost}, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp do_validate_ability(
         %{kind: :cast_restriction, condition: :attacked_this_step},
         _allow_grantor?
       ),
       do: :ok

  defp do_validate_ability(%{kind: :conditional_flash_sacrifice}, _allow_grantor?), do: :ok

  defp do_validate_ability(%{kind: :flashback, cost: cost} = ab, _allow_grantor?) do
    with :ok <- validate_spell_cost_list(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :bestow, cost: cost} = ab, _allow_grantor?) do
    with :ok <- validate_spell_cost_list(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :buyback, cost: cost} = ab, _allow_grantor?) do
    with :ok <- validate_non_x_spell_cost_list(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :dash, cost: cost}, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp do_validate_ability(%{kind: :morph, cost: cost} = ab, _allow_grantor?) do
    megamorph? = Map.get(ab, :megamorph?, false)

    with true <- is_boolean(megamorph?) || {:error, {:invalid_megamorph_flag, megamorph?, ab}},
         :ok <- check_turn_face_up_cost(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :disguise, cost: cost} = ab, _allow_grantor?) do
    with :ok <- check_turn_face_up_cost(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :madness, cost: cost} = ab, _allow_grantor?) do
    with :ok <- validate_non_x_spell_cost_list(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :suspend, count: count, cost: cost} = ab, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    cond do
      is_integer(count) and count > 0 ->
        validate_non_x_mana_cost(cost)

      count == :x_nonzero ->
        if Map.get(cost, :X, 0) >= 1 do
          validate_activated_mana_cost(cost)
        else
          {:error, {:invalid_suspend_x_cost, cost, ab}}
        end

      true ->
        {:error, {:invalid_suspend_count, count, ab}}
    end
  end

  defp do_validate_ability(%{kind: :foretell, cost: cost}, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp do_validate_ability(%{kind: :plot, cost: cost}, _allow_grantor?)
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp do_validate_ability(%{kind: :cost_reduction} = ab, _allow_grantor?) do
    mana = Map.get(ab, :mana)
    amount = Map.get(ab, :amount)
    condition = Map.get(ab, :condition)
    affinity? = Map.get(ab, :affinity?, false)

    with true <- is_boolean(affinity?) || {:error, {:invalid_cost_reduction_affinity, ab}},
         :ok <-
           (cond do
              is_map(mana) and not is_struct(mana) and is_nil(amount) ->
                validate_normalized_mana_cost(mana)

              not is_nil(amount) and is_nil(mana) ->
                validate_value_expr(amount, ab, MapSet.new())

              true ->
                {:error, {:invalid_cost_reduction, ab}}
            end),
         :ok <- validate_trigger_referents(amount, @no_trigger_refs, ab),
         :ok <- validate_cond_expr(condition, ab) do
      validate_trigger_referents(condition, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :additional_cost, cost: cost} = ab, _allow_grantor?) do
    if Map.has_key?(ab, :choice) do
      {:error, {:ambiguous_additional_cost, ab}}
    else
      with :ok <- validate_spell_cost_list(cost) do
        validate_trigger_referents(cost, @no_trigger_refs, ab)
      end
    end
  end

  defp do_validate_ability(%{kind: :additional_cost, choice: choices} = ab, _allow_grantor?)
       when is_list(choices) and length(choices) >= 2 do
    if List.improper?(choices) do
      {:error, {:invalid_additional_cost_choices, ab}}
    else
      validate_list(choices, &validate_additional_cost_choice(&1, ab))
    end
  end

  defp do_validate_ability(%{kind: :alternative_cost, cost: cost} = ab, _allow_grantor?) do
    condition = Map.get(ab, :condition)

    with :ok <- validate_spell_cost_list(cost),
         :ok <- validate_trigger_referents(cost, @no_trigger_refs, ab),
         :ok <- validate_cond_expr(condition, ab) do
      validate_trigger_referents(condition, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(%{kind: :cast_permission, from: from} = ab, _allow_grantor?) do
    add_cost = Map.get(ab, :additional_cost, [])
    condition = Map.get(ab, :condition)

    with true <-
           from in [:your_graveyard, :exile] ||
             {:error, {:invalid_cast_permission_from, from, ab}},
         :ok <- if(add_cost == [], do: :ok, else: validate_spell_cost_list(add_cost)),
         :ok <- validate_trigger_referents(add_cost, @no_trigger_refs, ab),
         :ok <- validate_cond_expr(condition, ab) do
      validate_trigger_referents(condition, @no_trigger_refs, ab)
    end
  end

  defp do_validate_ability(
         %{
           kind: :replacement,
           event: :enters_battlefield,
           applies_to: :self,
           replace_with: replace_with
         } = ab,
         allow_grantor?
       ) do
    condition = Map.get(ab, :condition)

    refs =
      @no_trigger_refs
      |> Map.put(:allow_grantor?, allow_grantor?)
      |> Map.put(:allow_was_cast?, true)

    with :ok <- validate_replacement_transform(replace_with, ab),
         :ok <- validate_trigger_referents(replace_with, refs, ab),
         :ok <- validate_cond_expr(condition, ab) do
      validate_trigger_referents(condition, refs, ab)
    end
  end

  defp do_validate_ability(
         %{
           kind: :replacement,
           event: :turned_face_up,
           applies_to: :self,
           replace_with: {:enters_with_counters, kind, count} = replace_with
         } = ab,
         allow_grantor?
       )
       when is_binary(kind) do
    condition = Map.get(ab, :condition)

    refs =
      @no_trigger_refs
      |> Map.put(:allow_grantor?, allow_grantor?)
      |> Map.put(:allow_was_cast?, false)

    with :ok <- validate_entry_counters(kind, count, ab),
         :ok <- validate_trigger_referents(replace_with, refs, ab),
         :ok <- validate_cond_expr(condition, ab) do
      validate_trigger_referents(condition, refs, ab)
    end
  end

  defp do_validate_ability(
         %{kind: :replacement, event: :turned_face_up, applies_to: :self, replace_with: rw} = ab,
         _allow_grantor?
       ) do
    {:error, {:unsupported_turned_face_up_replacement, rw, ab}}
  end

  # CR 614.1 / CR 615.1: Static replacement and prevention abilities.
  defp do_validate_ability(
         %{kind: kind, pattern: pattern, modification: modification} = ab,
         allow_grantor?
       )
       when kind in [:replacement, :prevention] do
    refs = Map.put(@no_trigger_refs, :allow_grantor?, allow_grantor?)

    with :ok <- validate_replacement_pattern(pattern, ab, :static),
         :ok <- validate_trigger_referents(pattern, refs, ab),
         :ok <- validate_replacement_modification(modification, ab),
         :ok <- validate_replacement_pair(pattern, modification, ab),
         :ok <- validate_trigger_referents(modification, refs, ab) do
      validate_source_zones(Map.get(ab, :source_zones, [:battlefield]))
    end
  end

  defp do_validate_ability(
         %{kind: :opening_hand, action: :begin_on_battlefield},
         _allow_grantor?
       ),
       do: :ok

  defp do_validate_ability(
         %{kind: :deck_rule, rule: {:any_number_in_deck, name}},
         _allow_grantor?
       )
       when is_binary(name) and byte_size(name) > 0,
       do: :ok

  # CR 100.2a: A card may override the four-copy deck limit with a finite cap of
  # its own ("A deck can have up to N cards named <itself>.").
  defp do_validate_ability(
         %{kind: :deck_rule, rule: {:max_in_deck, name, limit}},
         _allow_grantor?
       )
       when is_binary(name) and byte_size(name) > 0 and is_integer(limit) and limit >= 1,
       do: :ok

  defp do_validate_ability(
         %{kind: :station_striation, threshold: n, abilities: [_ | _] = abs} = ab,
         allow_grantor?
       )
       when is_integer(n) and n > 0 do
    if List.improper?(abs) do
      {:error, {:improper_station_striation_abilities, ab}}
    else
      validate_list(abs, &do_validate_ability(&1, allow_grantor?))
    end
  end

  defp do_validate_ability(other, _allow_grantor?), do: {:error, {:unsupported_ability, other}}

  defp validate_activated_ability(
         %{kind: :activated, cost: cost, effect: effect} = ab,
         allow_grantor?
       ) do
    targets = Map.get(ab, :targets, [])
    source_zones = Map.get(ab, :source_zones, [:battlefield])
    timing = Map.get(ab, :timing)
    activation_condition = Map.get(ab, :activation_condition)
    max_per_turn = Map.get(ab, :max_per_turn)
    has_sac_cost? = proper_list?(cost) and Enum.any?(cost, &match?({:sacrifice, _pred, _n}, &1))

    refs =
      @no_trigger_refs
      |> Map.put(:allow_grantor?, allow_grantor?)
      |> Map.put(:allow_sacrificed_cost_object?, has_sac_cost?)

    cond_refs = Map.put(@no_trigger_refs, :allow_grantor?, allow_grantor?)

    with :ok <- validate_cost_list(cost),
         :ok <- validate_activated_keyword_flags(ab, cost),
         :ok <- validate_grantor_in_cost(cost, allow_grantor?, ab),
         :ok <- validate_trigger_referents(cost, cond_refs, ab),
         :ok <- validate_cond_expr(activation_condition, ab, MapSet.new(), %{}),
         :ok <- validate_trigger_referents(activation_condition, cond_refs, ab),
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, cond_refs, ab),
         :ok <- validate_activation_effect(ab, effect, targets, refs),
         :ok <- validate_source_zones(source_zones),
         true <- timing in [nil, :sorcery, :instant] || {:error, {:invalid_timing, timing, ab}},
         true <-
           (is_nil(max_per_turn) or (is_integer(max_per_turn) and max_per_turn > 0)) ||
             {:error, {:invalid_max_per_turn, max_per_turn, ab}},
         max_per_object = Map.get(ab, :max_per_object),
         true <-
           (is_nil(max_per_object) or (is_integer(max_per_object) and max_per_object > 0)) ||
             {:error, {:invalid_max_per_object, max_per_object, ab}} do
      :ok
    end
  end

  defp validate_activation_effect(%{modes: modes} = ab, nil, [], refs) when is_list(modes),
    do: validate_modes(modes, Map.get(ab, :mode_count), refs, ab)

  defp validate_activation_effect(ab, effect, targets, refs) do
    with :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, ab),
         :ok <- validate_controller_slot_refs(effect, targets, ab) do
      validate_trigger_referents(effect, refs, ab)
    end
  end

  # --- Predicate and target validation ---

  @doc """
  Validates a closed `Preme.Predicate` AST in `:plain` context.

  Context-restricted predicates (such as `:single_target`, `:was_dealt_damage`,
  `:not_in_slot`, `:dealt_damage_by_self_this_turn`, `:put_in_graveyard_this_turn`,
  and slot-bound references like `{:controller, {:slot, id}}`) are rejected here
  and only accepted through their contextual entry points (target specs, zone
  object queries, trigger filters, or cost modifiers).

  When `root` is non-nil, it is attached as diagnostic context in returned
  `{:error, reason}` tuples.
  """
  @spec validate_predicate(term(), term()) :: :ok | {:error, term()}
  def validate_predicate(pred, root \\ nil), do: do_validate_predicate(pred, root, :plain)

  defp do_validate_predicate(atom, root, mode)
       when atom in [:player, :opponent, :controller, :any_target] and
              mode in [:battlefield_objects, :graveyard_objects] do
    {:error, {:non_object_predicate_in_zone_objects, atom, mode, root}}
  end

  defp do_validate_predicate(atom, _root, _mode) when atom in @predicate_atoms, do: :ok
  defp do_validate_predicate(:single_target, _root, :target_spec), do: :ok

  defp do_validate_predicate(
         :controller_dealt_combat_damage_by_self_this_turn,
         _root,
         :battlefield_objects
       ),
       do: :ok

  defp do_validate_predicate(:dealt_damage_by_self_this_turn, _root, :trigger_filter), do: :ok

  defp do_validate_predicate(:was_dealt_damage, _root, :target_spec), do: :ok

  defp do_validate_predicate(:put_in_graveyard_this_turn, _root, mode)
       when mode in [:target_spec, :graveyard_objects],
       do: :ok

  defp do_validate_predicate({:type, t}, _root, _mode) when t in @card_types, do: :ok

  defp do_validate_predicate({:subtype, s}, _root, _mode) when is_binary(s) and byte_size(s) > 0,
    do: :ok

  # CR 614.12a: A subtype chosen as the source entered ("of the chosen type").
  defp do_validate_predicate({:subtype, {:chosen, :creature_type}}, _root, mode)
       when mode != :payment, do: :ok

  defp do_validate_predicate({:supertype, st}, _root, _mode) when st in @supertypes, do: :ok
  defp do_validate_predicate({:color, c}, _root, _mode) when c in @card_colors, do: :ok

  defp do_validate_predicate({:color, {:chosen, :color}}, _root, mode) when mode != :payment,
    do: :ok

  defp do_validate_predicate({:keyword, kw}, _root, _mode), do: validate_queryable_keyword(kw)

  defp do_validate_predicate({:controller, rel}, _root, _mode)
       when rel in [:you, :opponent, :triggering_player], do: :ok

  # CR 608.2b / CR 601.2c: `{:controller, {:slot, id}}` is only valid in
  # target-bearing `:battlefield` object queries and cross-slot `TargetSpec`
  # filters (never in statics, enchant filters, replacements, or other zones).
  defp do_validate_predicate({:controller, {:slot, id}}, root, mode)
       when is_atom(id) and mode in [:battlefield_objects, :target_spec] do
    if id in TargetSpec.slot_ids(),
      do: :ok,
      else: predicate_error(:invalid_target_slot_id, id, root)
  end

  defp do_validate_predicate({:owner, rel}, _root, _mode) when rel in [:you, :opponent], do: :ok

  defp do_validate_predicate({:name, name}, _root, _mode)
       when is_binary(name) and byte_size(name) > 0, do: :ok

  defp do_validate_predicate({:not_in_slot, id}, root, :target_spec) when is_atom(id) do
    if id in TargetSpec.slot_ids(),
      do: :ok,
      else: predicate_error(:invalid_target_slot_id, id, root)
  end

  defp do_validate_predicate({:attached_to_slot, id}, root, mode)
       when is_atom(id) and mode in [:target_spec, :battlefield_objects] do
    if id in TargetSpec.slot_ids(),
      do: :ok,
      else: predicate_error(:invalid_target_slot_id, id, root)
  end

  defp do_validate_predicate({:in_zone, z}, _root, _mode)
       when z in [:graveyard, :your_graveyard, :your_hand, :exile, :battlefield],
       do: :ok

  defp do_validate_predicate({:targets_object, :self}, _root, mode)
       when mode in [:trigger_filter, :cost_modifier],
       do: :ok

  defp do_validate_predicate({:same_object, :self}, _root, :battlefield_objects), do: :ok

  defp do_validate_predicate({:same_object, {:slot, id}}, root, :battlefield_objects)
       when is_atom(id) do
    if id in TargetSpec.slot_ids(),
      do: :ok,
      else: predicate_error(:invalid_target_slot_id, id, root)
  end

  defp do_validate_predicate({:same_object, oid}, _root, _mode) when is_integer(oid), do: :ok
  defp do_validate_predicate({:same_name_as, :self}, _root, :battlefield_objects), do: :ok

  defp do_validate_predicate({:same_name_as, :triggering_object}, _root, :battlefield_objects),
    do: :ok

  defp do_validate_predicate({:same_name_as, {:slot, id}}, root, :battlefield_objects)
       when is_atom(id) do
    if id in TargetSpec.slot_ids(),
      do: :ok,
      else: predicate_error(:invalid_target_slot_id, id, root)
  end

  defp do_validate_predicate({:same_name_as, name}, _root, _mode)
       when is_binary(name) and byte_size(name) > 0,
       do: :ok

  defp do_validate_predicate(
         {:stat_cmp, :power, :lt, {:source_stat, :power}},
         _root,
         :target_spec
       ),
       do: :ok

  defp do_validate_predicate({:stat_cmp, stat, op, n}, _root, _mode)
       when stat in [:power, :toughness] and op in @cmp_ops and is_integer(n),
       do: :ok

  defp do_validate_predicate({:has_counter, kind}, root, _mode) do
    if valid_permanent_counter_kind?(kind) do
      :ok
    else
      predicate_error(:unsupported_counter_kind, kind, root)
    end
  end

  defp do_validate_predicate({:mana_value_eq, :x}, _root, mode) when mode != :payment, do: :ok

  defp do_validate_predicate({:mana_value_eq, n}, _root, _mode) when is_integer(n) and n >= 0,
    do: :ok

  defp do_validate_predicate({:mana_value_cmp, op, :x}, _root, mode)
       when mode != :payment and op in @cmp_ops, do: :ok

  defp do_validate_predicate({:first_spell_cast_this_turn, zone_req}, _root, _mode)
       when zone_req in [:any, :exile],
       do: :ok

  defp do_validate_predicate({:mana_value_cmp, op, n}, _root, _mode)
       when op in @cmp_ops and is_integer(n) and n >= 0,
       do: :ok

  defp do_validate_predicate({:mana_value_cmp, op, {:source_stat, :power}}, _root, :target_spec)
       when op in @cmp_ops,
       do: :ok

  defp do_validate_predicate({comb, list}, root, mode)
       when comb in [:and, :or] and is_list(list) do
    if list == [] or List.improper?(list) do
      predicate_error(:invalid_predicate, {comb, list}, root)
    else
      validate_list(list, &do_validate_predicate(&1, root, mode))
    end
  end

  defp do_validate_predicate({:not, inner}, root, mode),
    do: do_validate_predicate(inner, root, mode)

  defp do_validate_predicate({:source_matches, inner}, root, mode),
    do: do_validate_predicate(inner, root, mode)

  defp do_validate_predicate(other, root, _mode),
    do: predicate_error(:unsupported_predicate, other, root)

  defp predicate_error(tag, val, nil), do: {:error, {tag, val}}
  defp predicate_error(tag, val, root), do: {:error, {tag, val, root}}

  @doc """
  Validates a single `%Preme.TargetSpec{}` (CR 115.1).

  Checks that `:id` is a valid positional slot in `Preme.TargetSpec.slot_ids/0`,
  `:filter` is valid in `:target_spec` predicate context, `:count` is a
  well-formed target count (positive integer, `{:up_to, n}`, `{:range, min, max}`,
  or `{:if_kicked, kicked, base}`), `:constraint` is `nil`,
  `:different_controllers`, or `:same_zone` (requiring an object-only filter),
  and `:divide` is `nil`, `:x`, or a positive integer.
  """
  @spec validate_target_spec(term()) :: :ok | {:error, term()}
  def validate_target_spec(
        %TargetSpec{id: id, filter: filter, count: count, constraint: constraint, divide: divide} =
          spec
      ) do
    with true <- id in TargetSpec.slot_ids() || {:error, {:invalid_target_slot_id, id, spec}},
         :ok <- do_validate_predicate(filter, spec, :target_spec),
         :ok <- validate_target_count(count, spec),
         true <-
           constraint in [nil, :different_controllers, :same_zone] ||
             {:error, {:invalid_target_constraint, constraint, spec}},
         true <-
           (constraint != :same_zone or not target_spec_can_match_player?(spec)) ||
             {:error, {:same_zone_requires_object_filter, spec}},
         true <-
           (is_nil(divide) or divide == :x or (is_integer(divide) and divide > 0)) ||
             {:error, {:invalid_target_divide, divide, spec}} do
      :ok
    end
  end

  def validate_target_spec(other), do: {:error, {:invalid_target_spec, other}}

  @doc """
  Validates a proper list of `%Preme.TargetSpec{}` entries.

  In addition to validating each entry via `validate_target_spec/1`, enforces
  that all slot IDs are unique and that every cross-slot predicate reference
  (`:not_in_slot`, `:attached_to_slot`, `:controller` slot) refers to an earlier
  slot in declaration order—with `{:controller, {:slot, id}}` further requiring
  that the referenced slot can match a player (CR 601.2c).
  """
  @spec validate_target_specs(term()) :: :ok | {:error, term()}
  def validate_target_specs(specs) when is_list(specs) do
    if List.improper?(specs) do
      {:error, {:invalid_target_specs, specs}}
    else
      validate_proper_target_specs(specs)
    end
  end

  def validate_target_specs(other), do: {:error, {:invalid_target_specs, other}}

  defp validate_proper_target_specs(specs) do
    with :ok <- validate_list(specs, &validate_target_spec/1),
         :ok <- validate_unique_target_slot_ids(specs) do
      validate_cross_slot_refs(specs, %{}, %{})
    end
  end

  defp validate_unique_target_slot_ids(specs) do
    ids = Enum.map(specs, & &1.id)

    if length(Enum.uniq(ids)) != length(ids) do
      {:error, {:duplicate_target_slot_ids, ids}}
    else
      :ok
    end
  end

  defp validate_cross_slot_refs([], _seen, _seen_players), do: :ok

  defp validate_cross_slot_refs(
         [%TargetSpec{id: id, filter: filter} = spec | rest],
         seen,
         seen_players
       ) do
    case check_pred_slot_refs(filter, seen, seen_players, spec) do
      :ok ->
        next_players =
          if target_spec_can_match_player?(spec),
            do: Map.put(seen_players, id, true),
            else: seen_players

        validate_cross_slot_refs(rest, Map.put(seen, id, true), next_players)

      {:error, _} = err ->
        err
    end
  end

  defp check_pred_slot_refs(filter, seen, seen_players, spec) do
    TargetSpec.find_reference(filter, fn tag, id ->
      available = if tag == :controller_slot, do: seen_players, else: seen
      unless Map.has_key?(available, id), do: {:error, {:invalid_cross_slot_ref, tag, id, spec}}
    end) || :ok
  end

  # --- Continuous-effect modifications ---

  @doc """
  Validates a single continuous-effect modification in floating `:effect` scope
  (CR 613).

  Supports Layer 2 control changes, Layer 3 name changes, Layer 4 type/subtype
  changes, Layer 5 color changes, Layer 6 ability removal, keyword/ability
  grants, and protection grants, Layer 7b/7c power/toughness changes, `{:rule, _}`
  rule modifications, and `{:player, _}` player keyword grants. Layer 1 copy
  modifications and `:static`-only modifications (such as Layer 7a CDAs and
  scaled Layer 7c modifiers) are rejected here.
  """
  @spec validate_modification(term()) :: :ok | {:error, term()}
  def validate_modification(mod), do: validate_modification(mod, :effect, nil)

  defp validate_modification({:layer6, {:grant_keyword, kw}}, _scope, _slots),
    do: validate_keyword(kw)

  defp validate_modification({:layer7a, {:set_pt_cda, value_expr}} = mod, :static, _slots) do
    validate_value_expr(value_expr, mod, MapSet.new())
  end

  defp validate_modification(
         {:layer7a, {:set_pt_cda_pair, p_expr, t_expr}} = mod,
         :static,
         _slots
       ) do
    with :ok <- validate_value_expr(p_expr, mod, MapSet.new()) do
      validate_value_expr(t_expr, mod, MapSet.new())
    end
  end

  defp validate_modification({:layer7a, {:set_cda_power, value_expr}} = mod, :static, _slots) do
    validate_value_expr(value_expr, mod, MapSet.new())
  end

  defp validate_modification({:layer7c, {:modify_pt, {dp, dt}}}, _scope, _slots)
       when is_integer(dp) and is_integer(dt),
       do: :ok

  defp validate_modification({:layer7c, {:modify_pt, {dp, dt}}} = mod, :effect, slots) do
    with :ok <- validate_value_expr(dp, mod, slots || MapSet.new()) do
      validate_value_expr(dt, mod, slots || MapSet.new())
    end
  end

  defp validate_modification(
         {:layer7c, {:modify_pt_scaled, {dp, dt}, count_expr}} = mod,
         :static,
         _slots
       )
       when is_integer(dp) and is_integer(dt) do
    validate_value_expr(count_expr, mod, MapSet.new())
  end

  defp validate_modification({:rule, rule}, _scope, _slots) when rule in @rule_modifications,
    do: :ok

  defp validate_modification({:rule, {:cant_attack_player, :controller}}, _scope, _slots), do: :ok

  defp validate_modification(
         {:rule, {:cant_attack_player_or_planeswalkers, :controller}},
         _scope,
         _slots
       ),
       do: :ok

  defp validate_modification(
         {:rule, {:cant_be_blocked_by, {:stat_cmp, :power, :lt, {:source_stat, :power}}}},
         :static,
         _slots
       ),
       do: :ok

  defp validate_modification({:rule, {:cant_be_blocked_by, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:can_block_only, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:cant_block_attackers, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:cant_block_object, subj}} = mod, :effect, slots) do
    validate_singular_object_subject_expr(subj, mod, slots || MapSet.new(), %{})
  end

  defp validate_modification({:rule, {:cant_be_countered_filter, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:conditional_flash, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:extra_land_plays, n}}, _scope, _slots)
       when is_integer(n) and n > 0,
       do: :ok

  defp validate_modification({:rule, {:look_top_of_library, :you}}, _scope, _slots), do: :ok

  defp validate_modification({:rule, {:set_max_hand_size, :infinity}}, _scope, _slots), do: :ok

  defp validate_modification(
         {:rule, {:block_non_mana_activated_abilities, {:chosen, :card_name}}},
         _scope,
         _slots
       ),
       do: :ok

  defp validate_modification({:rule, {:spend_any_mana, pred}} = mod, _scope, _slots) do
    validate_predicate(pred, mod)
  end

  defp validate_modification({:rule, {:ignore_landwalk, kw}}, _scope, _slots)
       when kw in @landwalk_keywords,
       do: :ok

  defp validate_modification({:rule, :cant_cycle}, _scope, _slots), do: :ok

  defp validate_modification({:rule, {:cycling_cost_reduction, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, {:ninjutsu_cost_reduction, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, {:block_additional, n}}, _scope, _slots)
       when is_integer(n) and n > 0,
       do: :ok

  defp validate_modification({:rule, {:buyback_cost_reduction, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, {:dash_cost_reduction, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, {:morph_cost_increase, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, {:foretell_cost_reduction, cost}}, _scope, _slots)
       when is_map(cost) and not is_struct(cost) do
    validate_normalized_mana_cost(cost)
  end

  defp validate_modification({:rule, :foretell_any_turn}, _scope, _slots), do: :ok

  defp validate_modification({:rule, {:must_attack_player, _pid}}, :effect, _slots), do: :ok

  defp validate_modification({:rule, {:play_permission, spec}} = mod, scope, _slots)
       when is_map(spec) and not is_struct(spec) do
    allowed_keys = [
      :from,
      :allow_lands?,
      :as_adventure?,
      :filter,
      :per_permanent_type_per_turn?,
      :mana_of_any_type?
    ]

    extra = Map.keys(spec) -- allowed_keys
    from = Map.get(spec, :from)
    filter = Map.get(spec, :filter, :any)

    with true <- extra == [] || {:error, {:invalid_play_permission_mod, mod}},
         true <-
           from in [:your_graveyard, :exile, :your_top_of_library] ||
             {:error, {:invalid_play_permission_mod, mod}},
         :ok <- validate_play_permission_filter(filter, scope, mod) do
      validate_play_permission_flags(spec, mod)
    end
  end

  defp validate_modification({:rule, {:cost_reduction, spec}} = mod, _scope, _slots)
       when is_map(spec) and not is_struct(spec) do
    extra = Map.keys(spec) -- [:filter, :mana, :amount]
    filter = Map.get(spec, :filter, :any)

    with true <- extra == [] || {:error, {:invalid_cost_reduction_mod, mod}},
         :ok <- do_validate_predicate(filter, mod, :cost_modifier) do
      validate_cost_reduction_spec_value(Map.get(spec, :mana), Map.get(spec, :amount), mod)
    end
  end

  defp validate_modification({:rule, {:cost_increase, spec}} = mod, _scope, _slots)
       when is_map(spec) and not is_struct(spec) do
    extra = Map.keys(spec) -- [:filter, :mana, :amount]
    filter = Map.get(spec, :filter, :any)

    with true <- extra == [] || {:error, {:invalid_cost_increase_mod, mod}},
         :ok <- do_validate_predicate(filter, mod, :cost_modifier) do
      validate_cost_reduction_spec_value(Map.get(spec, :mana), Map.get(spec, :amount), mod)
    end
  end

  defp validate_modification(
         {:rule, {:alt_cost_permission, %{kind: :without_paying, from: :hand}}},
         _scope,
         _slots
       ),
       do: :ok

  # CR 613.1b: Layer 2 control-changing effects.
  defp validate_modification({:layer2, {:set_controller, :source_controller}}, _scope, _slots),
    do: :ok

  defp validate_modification({:layer2, {:set_controller, :chosen_opponent}}, :effect, _slots),
    do: :ok

  defp validate_modification({:layer2, {:set_controller, {:player, pid}}}, _scope, _slots)
       when not is_nil(pid),
       do: :ok

  # Target-slot and player-subject controllers are resolved when a spell or
  # ability registers a floating continuous effect (`:effect` scope only).
  defp validate_modification({:layer2, {:set_controller, {:slot, id}}} = mod, :effect, slots)
       when is_atom(id) do
    cond do
      is_nil(slots) ->
        if id in TargetSpec.slot_ids(),
          do: :ok,
          else: {:error, {:invalid_target_slot_id, id, mod}}

      MapSet.member?(slots, id) ->
        :ok

      true ->
        {:error, {:unbound_target_slot, id, mod}}
    end
  end

  defp validate_modification({:layer2, {:set_controller, subj}} = mod, :effect, slots) do
    case validate_singular_player_subject_expr(subj, mod, slots) do
      :ok -> :ok
      {:error, _} -> {:error, {:unsupported_modification, mod}}
    end
  end

  # CR 612.8: Layer 3 name-setting effects.
  defp validate_modification({:layer3, {:set_name, name}}, _scope, _slots)
       when is_binary(name) and name != "",
       do: :ok

  # CR 205.1a–b / CR 613.1d: Layer 4 type and subtype changes.
  defp validate_modification({:layer4, {:type_change, spec}}, _scope, _slots) when is_map(spec) do
    with :ok <- validate_type_part(Map.get(spec, :card_types, :keep), &(&1 in @card_types)),
         :ok <-
           validate_type_part(Map.get(spec, :subtypes, :keep), fn
             st when is_binary(st) -> st != ""
             {:chosen, :creature_type} -> true
             _ -> false
           end),
         true <-
           is_boolean(Map.get(spec, :all_creature_types?, false)) ||
             {:error, {:invalid_type_change, spec}},
         true <-
           Map.keys(spec) -- [:card_types, :subtypes, :all_creature_types?] == [] ||
             {:error, {:invalid_type_change_keys, spec}},
         true <-
           (spec != %{} and
              (Map.get(spec, :card_types, :keep) != :keep or
                 Map.get(spec, :subtypes, :keep) != :keep or
                 Map.get(spec, :all_creature_types?, false))) ||
             {:error, {:empty_type_change, spec}} do
      :ok
    end
  end

  # CR 613.1e: Layer 5 color changes (`[]` represents colorless).
  defp validate_modification({:layer5, {:set_colors, colors}}, _scope, _slots)
       when is_list(colors) do
    if not List.improper?(colors) and Enum.all?(colors, &(&1 in @card_colors)) and
         Enum.uniq(colors) == colors,
       do: :ok,
       else: {:error, {:invalid_colors, colors}}
  end

  # CR 613.1f: Layer 6 ability removal and granted abilities.
  defp validate_modification({:layer6, :lose_all_abilities}, _scope, _slots), do: :ok
  defp validate_modification({:layer6, :grant_madness_equal_mana_cost}, _scope, _slots), do: :ok

  defp validate_modification(
         {:layer6, {:grant_ability, %{kind: :flashback, cost: :card_mana_cost}}},
         _scope,
         _slots
       ),
       do: :ok

  defp validate_modification(
         {:layer6,
          {:grant_ability,
           %{kind: :foretell, cost: {:card_mana_cost_reduced, red_cost}} = ability}},
         _scope,
         _slots
       )
       when is_map(red_cost) and not is_struct(red_cost) do
    extra = Map.keys(ability) -- [:kind, :cost, :skip_if_has_foretell?, :id, :line, :text]
    skip? = Map.get(ability, :skip_if_has_foretell?, false)

    with true <- extra == [] || {:error, {:ungrantable_ability, ability}},
         true <- is_boolean(skip?) || {:error, {:ungrantable_ability, ability}} do
      validate_normalized_mana_cost(red_cost)
    end
  end

  defp validate_modification({:layer6, {:grant_ability, %{kind: kind} = ability}}, _scope, _slots)
       when kind in @grantable_permanent_ability_kinds,
       do: validate_ability(ability, allow_grantor?: true)

  defp validate_modification({:layer6, {:grant_ability, ability}}, _scope, _slots),
    do: {:error, {:ungrantable_ability, ability}}

  # CR 613.4b: Layer 7b base power and toughness.
  defp validate_modification({:layer7b, {:set_base_pt, {p, t}}}, _scope, _slots)
       when is_integer(p) and is_integer(t) and p >= 0 and t >= 0,
       do: :ok

  # CR 613.1f / CR 702.16n: Layer 6 static protection from a quality list with
  # Aura self-exemption, or protection from the source permanent's chosen color.
  defp validate_modification({:layer6, {:grant_protection, preds, :exempt_self}}, _scope, _slots)
       when is_list(preds) and preds != [] do
    if List.improper?(preds) do
      {:error, {:unsupported_modification, {:layer6, {:grant_protection, preds, :exempt_self}}}}
    else
      validate_predicate_list(preds)
    end
  end

  defp validate_modification({:layer6, {:grant_protection_chosen_color, mode}}, _scope, _slots)
       when mode in [:normal, :exempt_self],
       do: :ok

  # CR 613.10 / CR 702.11c / CR 702.16a / CR 702.18a: Keywords players can have.
  defp validate_modification({:player, {:grant_keyword, kw}}, _scope, _slots)
       when kw in [:hexproof, :shroud],
       do: :ok

  defp validate_modification({:player, {:grant_keyword, {:protection, pred}}}, _scope, _slots),
    do: validate_predicate(pred)

  # CR 613.1a: Layer 1 copy effects are not represented as continuous-effect
  # modifications; copy effects are validated as `:enter_as_copy` replacement
  # transforms or `:copy_of` token specs.
  defp validate_modification(other, _scope, _slots),
    do: {:error, {:unsupported_modification, other}}

  defp validate_type_part(:keep, _ok?), do: :ok

  defp validate_type_part({tag, list}, ok?)
       when tag in [:set, :add] and is_list(list) and list != [] do
    if not List.improper?(list) and Enum.all?(list, ok?),
      do: :ok,
      else: {:error, {:invalid_type_change_part, {tag, list}}}
  end

  defp validate_type_part(other, _ok?), do: {:error, {:invalid_type_change_part, other}}

  # --- Keywords and costs ---

  @doc """
  Validates a bare keyword atom (see `supported_keywords/0`) or parameterized
  keyword tuple (such as `{:ward, costs}`, `{:hexproof_from, pred}`,
  `{:protection, quality}`, `{:crew, n}`, `{:squad, cost}`,
  `{:offspring, cost}`, and numeric keyword parameters).

  Bare atoms for cost-bearing or parameterized keywords that are only valid in
  `{:keyword, kw}` predicate queries (such as `:cycling` and `:morph`) are
  rejected here.
  """
  @spec validate_keyword(term()) :: :ok | {:error, term()}
  def validate_keyword(kw) when kw in @keyword_atoms, do: :ok
  def validate_keyword({:hexproof_from, pred}), do: validate_predicate(pred)
  def validate_keyword({:ward, costs}), do: validate_ward_cost_list(costs)
  def validate_keyword({:crew, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:bushido, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:soulshift, n}) when is_integer(n) and n >= 0, do: :ok
  def validate_keyword({:bloodthirst, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword(:bloodthirst_x), do: :ok
  def validate_keyword({:toxic, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:afterlife, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:dredge, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:mobilize, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:fabricate, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:renown, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:modular, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:graft, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:devour, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:rampage, n}) when is_integer(n) and n > 0, do: :ok

  def validate_keyword({kind, cost}) when kind in [:squad, :offspring] and is_map(cost),
    do: validate_non_x_mana_cost(cost)

  def validate_keyword({:casualty, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:fading, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:vanishing, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:backup, n}) when is_integer(n) and n > 0, do: :ok
  def validate_keyword({:typecycling, v}) when is_binary(v) and v != "", do: :ok
  def validate_keyword({:protection, :everything}), do: :ok
  def validate_keyword({:protection, pred}), do: validate_predicate(pred)
  def validate_keyword(other), do: {:error, {:unsupported_keyword, other}}

  # CR 702: Cost-bearing and parameterized keyword abilities may be queried by
  # bare atom in `{:keyword, kw}` predicates, but bare atoms are never valid in
  # keyword grants (`validate_keyword/1`).
  defp validate_queryable_keyword(kw)
       when kw in [
              :cycling,
              :echo,
              :unearth,
              :cumulative_upkeep,
              :encore,
              :ninjutsu,
              :bloodthirst,
              :toxic,
              :backup,
              :buyback,
              :dash,
              :morph,
              :megamorph,
              :disguise,
              :madness,
              :suspend,
              :foretell,
              :plot
            ],
       do: :ok

  defp validate_queryable_keyword(kw), do: validate_keyword(kw)

  defp validate_activated_keyword_flags(ab, cost) do
    cycling? = Map.get(ab, :cycling?, false)
    unearth? = Map.get(ab, :unearth?, false)
    encore? = Map.get(ab, :encore?, false)
    ninjutsu? = Map.get(ab, :ninjutsu?, false)
    station? = Map.get(ab, :station?, false)

    cond do
      not is_boolean(cycling?) -> {:error, {:invalid_cycling_flag, cycling?, ab}}
      not is_boolean(unearth?) -> {:error, {:invalid_unearth_flag, unearth?, ab}}
      not is_boolean(encore?) -> {:error, {:invalid_encore_flag, encore?, ab}}
      not is_boolean(ninjutsu?) -> {:error, {:invalid_ninjutsu_flag, ninjutsu?, ab}}
      not is_boolean(station?) -> {:error, {:invalid_station_flag, station?, ab}}
      cycling? -> validate_cycling_cost_list(cost, ab)
      true -> :ok
    end
  end

  defp validate_cycling_cost_list(cost, ab) do
    case Enum.find(cost, &forbidden_cycling_cost_element?/1) do
      nil -> :ok
      bad -> {:error, {:forbidden_cycling_cost_element, bad, ab}}
    end
  end

  defp forbidden_cycling_cost_element?({:mana, mc}) when is_map(mc), do: Map.has_key?(mc, :X)
  defp forbidden_cycling_cost_element?(:tap), do: true
  defp forbidden_cycling_cost_element?({:sacrifice, :self}), do: true
  defp forbidden_cycling_cost_element?({:exile, :self}), do: true
  defp forbidden_cycling_cost_element?({:exile_from_graveyard, :self}), do: true
  defp forbidden_cycling_cost_element?({:return_to_hand, :self}), do: true
  defp forbidden_cycling_cost_element?({:add_counters, :self, _, _}), do: true
  defp forbidden_cycling_cost_element?({:remove_counters, :self, _, _}), do: true
  defp forbidden_cycling_cost_element?(_), do: false

  @doc """
  Validates a non-empty cost list for `:ward` keywords (CR 702.21a) and
  `:counter_unless_pays` effects.

  Permits only non-X mana costs (`{:mana, cost}`) and positive life payments
  (`{:pay_life, n}`), then checks duplicate-cost limits via
  `Preme.CostLimits.check/2`.
  """
  @spec validate_ward_cost_list(term()) :: :ok | {:error, term()}
  def validate_ward_cost_list(costs) when is_list(costs) and costs != [] do
    if List.improper?(costs) do
      {:error, {:invalid_ward_cost_list, costs}}
    else
      with :ok <- validate_list(costs, &validate_ward_cost_element/1) do
        Preme.CostLimits.check(costs, :ir)
      end
    end
  end

  def validate_ward_cost_list(other), do: {:error, {:invalid_ward_cost_list, other}}

  defp validate_ward_cost_element({:mana, cost}) when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp validate_ward_cost_element({:pay_life, n}) when is_integer(n) and n > 0, do: :ok
  defp validate_ward_cost_element(other), do: {:error, {:unsupported_ward_cost_element, other}}

  @doc """
  Validates a non-empty cost list for `:may_pay_cost` effects (and cumulative
  upkeep unit costs in `:branch` mode).

  ## Modes

  - `:reflexive` (default) — permits activated mana costs (including `:X`),
    positive life or energy payments, and random discard.
  - `:branch` — permits single-element `{:discard, pred, count}` or
    `{:sacrifice, pred, count}`, or lists of non-X mana costs (or `:chosen_x`),
    positive life or energy payments, random discard, and self counter
    additions.

  Multi-element lists are checked for duplicate cost clauses via
  `Preme.CostLimits.check/2`.
  """
  @spec validate_optional_cost_list(term(), :reflexive | :branch) :: :ok | {:error, term()}
  def validate_optional_cost_list(costs, mode \\ :reflexive)

  def validate_optional_cost_list([{:discard, pred, count}], :branch)
      when is_integer(count) and count > 0 do
    validate_predicate(pred)
  end

  def validate_optional_cost_list([{:sacrifice, pred, count}], :branch)
      when is_integer(count) and count > 0 do
    validate_predicate(pred)
  end

  def validate_optional_cost_list(costs, :reflexive) when is_list(costs) and costs != [] do
    if List.improper?(costs) do
      {:error, {:invalid_optional_cost_list, costs}}
    else
      with :ok <- validate_list(costs, &validate_reflexive_optional_cost_element/1) do
        Preme.CostLimits.check(costs, :ir)
      end
    end
  end

  def validate_optional_cost_list(costs, :branch) when is_list(costs) and costs != [] do
    if List.improper?(costs) do
      {:error, {:invalid_optional_cost_list, costs}}
    else
      with :ok <- validate_list(costs, &validate_branch_optional_cost_element/1) do
        Preme.CostLimits.check(costs, :ir)
      end
    end
  end

  def validate_optional_cost_list(other, _mode),
    do: {:error, {:invalid_optional_cost_list, other}}

  defp validate_reflexive_optional_cost_element({:mana, cost})
       when is_map(cost) and not is_struct(cost) do
    validate_activated_mana_cost(cost)
  end

  defp validate_reflexive_optional_cost_element({:pay_life, n}) when is_integer(n) and n > 0,
    do: :ok

  defp validate_reflexive_optional_cost_element({:pay_energy, n}) when is_integer(n) and n > 0,
    do: :ok

  defp validate_reflexive_optional_cost_element({:discard_random, pred, count})
       when is_integer(count) and count > 0 do
    validate_predicate(pred)
  end

  defp validate_reflexive_optional_cost_element(other),
    do: {:error, {:unsupported_optional_cost_element, other}}

  defp validate_branch_optional_cost_element({:mana, :chosen_x}), do: :ok

  defp validate_branch_optional_cost_element({:mana, cost})
       when is_map(cost) and not is_struct(cost) do
    validate_non_x_mana_cost(cost)
  end

  defp validate_branch_optional_cost_element({:pay_life, n}) when is_integer(n) and n > 0, do: :ok

  defp validate_branch_optional_cost_element({:pay_energy, n}) when is_integer(n) and n > 0,
    do: :ok

  defp validate_branch_optional_cost_element({:discard_random, pred, count})
       when is_integer(count) and count > 0 do
    validate_predicate(pred)
  end

  defp validate_branch_optional_cost_element({:add_counters, :self, kind, n})
       when is_binary(kind) and is_integer(n) and n > 0 do
    if valid_permanent_counter_kind?(kind),
      do: :ok,
      else: {:error, {:unsupported_counter_kind, kind}}
  end

  defp validate_branch_optional_cost_element(other),
    do: {:error, {:unsupported_optional_cost_element, other}}

  @doc """
  Validates a non-empty list of spell cost elements used by `:flashback`,
  `:bestow`, `:buyback`, `:madness`, `:morph`, `:disguise`,
  `:additional_cost`, `:alternative_cost`, and `:cast_permission` abilities.

  Permits activated mana costs, positive life payments, sacrifice, discard,
  random discard, bounce, graveyard or permanent exile, hand reveal, counter
  addition to other permanents, and counter removal among permanents, subject
  to `Preme.CostLimits.check/2`.
  """
  @spec validate_spell_cost_list(term()) :: :ok | {:error, term()}
  def validate_spell_cost_list(costs) when is_list(costs) and costs != [] do
    if List.improper?(costs) do
      {:error, {:invalid_spell_cost_list, costs}}
    else
      with :ok <- validate_list(costs, &validate_spell_cost_element/1) do
        Preme.CostLimits.check(costs, :ir)
      end
    end
  end

  def validate_spell_cost_list(other), do: {:error, {:invalid_spell_cost_list, other}}

  defp check_turn_face_up_cost(cost) do
    with :ok <- validate_spell_cost_list(cost) do
      validate_list(cost, &Preme.TurnFaceUpCost.check/1)
    end
  end

  defp validate_non_x_spell_cost_list(costs) when is_list(costs) and costs != [] do
    with :ok <- validate_spell_cost_list(costs) do
      if Enum.any?(costs, &cost_element_has_x?/1) do
        {:error, {:unsupported_x_in_spell_cost, costs}}
      else
        :ok
      end
    end
  end

  defp validate_non_x_spell_cost_list(other), do: {:error, {:invalid_spell_cost_list, other}}

  defp cost_element_has_x?({:mana, mc}) when is_map(mc), do: Map.get(mc, :X, 0) > 0
  defp cost_element_has_x?(_), do: false

  defp validate_spell_cost_element({:mana, cost}) when is_map(cost) and not is_struct(cost) do
    validate_activated_mana_cost(cost)
  end

  defp validate_spell_cost_element({:sacrifice, pred, count})
       when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  defp validate_spell_cost_element({:discard, pred, count})
       when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  defp validate_spell_cost_element({:discard_random, pred, count})
       when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  defp validate_spell_cost_element({:pay_life, n}) when is_integer(n) and n > 0, do: :ok

  defp validate_spell_cost_element({kind, pred, count})
       when kind in [:return_to_hand, :exile_from_graveyard, :exile_permanent, :reveal_from_hand] and
              is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  defp validate_spell_cost_element({:add_counters_other, pred, kind, count})
       when is_binary(kind) and is_integer(count) and count > 0 do
    if valid_permanent_counter_kind?(kind) do
      do_validate_predicate(pred, nil, :payment)
    else
      {:error, {:unsupported_counter_kind, kind}}
    end
  end

  defp validate_spell_cost_element({:remove_counters_among, pred, :any, count})
       when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  defp validate_spell_cost_element({:remove_counters_among, pred, kind, count})
       when is_binary(kind) and is_integer(count) and count > 0 do
    if valid_permanent_counter_kind?(kind) do
      do_validate_predicate(pred, nil, :payment)
    else
      {:error, {:unsupported_counter_kind, kind}}
    end
  end

  defp validate_spell_cost_element(other),
    do: {:error, {:unsupported_spell_cost_element, other}}

  @doc """
  Validates a non-empty proper list of activated ability cost elements
  (CR 602.1) via `validate_cost_element/1` and enforces duplicate-cost limits
  via `Preme.CostLimits.check/2`.
  """
  @spec validate_cost_list(term()) :: :ok | {:error, term()}
  def validate_cost_list(costs) when is_list(costs) and costs != [] do
    if List.improper?(costs) do
      {:error, {:invalid_cost_list, costs}}
    else
      with :ok <- validate_list(costs, &validate_cost_element/1) do
        Preme.CostLimits.check(costs, :ir)
      end
    end
  end

  def validate_cost_list(other), do: {:error, {:invalid_cost_list, other}}

  @doc """
  Validates a single activated ability cost element (tap, sacrifice, exile,
  bounce, discard, counter addition or removal, loyalty delta, life or energy
  payment, hand reveal, unblocked-attacker bounce, `:unpayable`, or mana cost).
  """
  @spec validate_cost_element(term()) :: :ok | {:error, term()}
  def validate_cost_element(:tap), do: :ok
  def validate_cost_element({:sacrifice, :self}), do: :ok
  def validate_cost_element({:exile, :self}), do: :ok
  def validate_cost_element({:exile_from_graveyard, :self}), do: :ok
  def validate_cost_element({:return_to_hand, :self}), do: :ok
  def validate_cost_element({:tap_object, :grantor}), do: :ok

  def validate_cost_element({:tap_objects, pred, count} = elem)
      when is_integer(count) and count > 0 do
    do_validate_predicate(pred, elem, :payment)
  end

  def validate_cost_element({:tap_creatures_total_power, n}) when is_integer(n) and n > 0, do: :ok

  def validate_cost_element({:remove_counters, :self, kind, count})
      when is_binary(kind) and is_integer(count) and count > 0 do
    if valid_permanent_counter_kind?(kind),
      do: :ok,
      else: {:error, {:unsupported_counter_kind, kind}}
  end

  def validate_cost_element({:add_counters, :self, kind, count})
      when is_binary(kind) and is_integer(count) and count > 0 do
    if valid_permanent_counter_kind?(kind),
      do: :ok,
      else: {:error, {:unsupported_counter_kind, kind}}
  end

  def validate_cost_element({:sacrifice, pred, count}) when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  def validate_cost_element({:discard, :self}), do: :ok
  def validate_cost_element(:discard_hand), do: :ok

  def validate_cost_element({:discard, pred, count}) when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  def validate_cost_element({:discard_random, pred, count})
      when is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  def validate_cost_element({kind, pred, count})
      when kind in [:return_to_hand, :exile_from_graveyard, :exile_permanent, :reveal_from_hand] and
             is_integer(count) and count > 0 do
    do_validate_predicate(pred, nil, :payment)
  end

  def validate_cost_element({:add_counters_other, pred, kind, count})
      when is_binary(kind) and is_integer(count) and count > 0 do
    if valid_permanent_counter_kind?(kind),
      do: do_validate_predicate(pred, nil, :payment),
      else: {:error, {:unsupported_counter_kind, kind}}
  end

  def validate_cost_element({:loyalty, delta}) when is_integer(delta), do: :ok
  def validate_cost_element({:pay_life, n}) when is_integer(n) and n > 0, do: :ok
  def validate_cost_element({:pay_energy, n}) when is_integer(n) and n > 0, do: :ok
  def validate_cost_element(:reveal_self_from_hand), do: :ok

  def validate_cost_element({:return_unblocked_attacker, count})
      when is_integer(count) and count > 0,
      do: :ok

  def validate_cost_element(:unpayable), do: :ok
  def validate_cost_element({:mana, :card_mana_cost}), do: :ok

  def validate_cost_element({:mana, cost}) when is_map(cost) and not is_struct(cost) do
    validate_activated_mana_cost(cost)
  end

  def validate_cost_element(other), do: {:error, {:unsupported_cost_element, other}}

  # --- Effect AST validation ---

  @doc """
  Validates a canonical `Preme.IR.Op` effect AST (rejecting `nil` and any
  unrecognized constructor so there are no silent no-ops).

  First verifies that `Preme.IR.EffectScope.classify/1` recognizes the effect
  form, then validates all operands, nested predicates, option maps, durations,
  target slot references, and lexical bindings.

  ## Parameters

  - `effect` — canonical effect tuple (or `:end_turn`).
  - `allowed_slots` — `MapSet` or list of declared target slot atoms permitted
    in `{:slot, id}` references (defaults to an empty `MapSet`).
  - `bound_vars` — map of in-scope lexical bindings (`:events` from `:let`,
    `:objects` from `:let_objects`, `:int` from `:let_int`, plus the internal
    tracked-object marker inside delayed triggers).
  """
  @spec validate_effect(term(), MapSet.t(atom()) | [atom()], %{
          optional(atom()) => :events | :objects
        }) ::
          :ok | {:error, term()}
  def validate_effect(effect, allowed_slots \\ MapSet.new(), bound_vars \\ %{}) do
    slots = normalize_slot_set(allowed_slots)
    validate_scoped_effect(effect, slots, bound_vars)
  end

  defp validate_scoped_effect(effect, slots, vars) do
    with scope when scope != :unknown <- Preme.IR.EffectScope.classify(effect),
         {:ok, _shape} <- Preme.IR.EffectShape.describe(effect) do
      do_validate_effect(effect, slots, vars)
    else
      :unknown -> {:error, {:unsupported_effect, effect}}
    end
  end

  defp do_validate_effect({:add_mana, {:chosen, :color}, mult} = eff, slots, vars) do
    validate_pos_value_expr(mult, eff, slots, vars)
  end

  defp do_validate_effect({:add_mana, color, mult} = eff, slots, vars) when is_atom(color) do
    with true <- color in @mana_types || {:error, {:invalid_mana_type, color, eff}} do
      validate_pos_value_expr(mult, eff, slots, vars)
    end
  end

  defp do_validate_effect({:add_mana, map, mult} = eff, slots, vars)
       when is_map(map) and not is_struct(map) do
    with true <- map_size(map) > 0 || {:error, {:empty_mana_map, eff}},
         true <- Enum.all?(map, &valid_mana_entry?/1) || {:error, {:invalid_mana_map, map, eff}} do
      validate_pos_value_expr(mult, eff, slots, vars)
    end
  end

  defp do_validate_effect({:add_mana, color_or_map, mult, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:only_for, :persist_until_eot?, :on_spend_effect]
    has_only_for? = Map.has_key?(opts, :only_for)
    persist? = Map.get(opts, :persist_until_eot?, false)
    has_on_spend? = Map.has_key?(opts, :on_spend_effect)

    with true <- extra == [] || {:error, {:unknown_add_mana_opts, extra, eff}},
         true <- is_boolean(persist?) || {:error, {:invalid_add_mana_opts, opts, eff}},
         true <-
           (has_only_for? or persist? or has_on_spend?) ||
             {:error, {:empty_add_mana_opts, opts, eff}},
         :ok <- validate_scoped_effect({:add_mana, color_or_map, mult}, slots, vars),
         :ok <- if(has_only_for?, do: validate_mana_restriction(opts.only_for, eff), else: :ok) do
      if(has_on_spend?,
        do: validate_on_spend_effect(opts.on_spend_effect, eff, slots),
        else: :ok
      )
    end
  end

  defp do_validate_effect({:add_mana_choice, allowed, mult} = eff, slots, vars)
       when is_list(allowed) do
    cond do
      allowed == [] or List.improper?(allowed) ->
        {:error, {:invalid_mana_choice_list, allowed, eff}}

      not Enum.all?(allowed, &(&1 in @mana_types)) ->
        {:error, {:invalid_mana_choice_list, allowed, eff}}

      length(Enum.uniq(allowed)) != length(allowed) ->
        {:error, {:duplicate_mana_choice, allowed, eff}}

      true ->
        validate_pos_value_expr(mult, eff, slots, vars)
    end
  end

  defp do_validate_effect({:add_mana_choice, allowed, mult, opts} = eff, slots, vars)
       when is_list(allowed) and is_map(opts) and not is_struct(opts) do
    with :ok <- validate_add_mana_choice_opts(opts, eff),
         :ok <- validate_scoped_effect({:add_mana_choice, allowed, mult}, slots, vars) do
      if Map.has_key?(opts, :only_for),
        do: validate_mana_restriction(opts.only_for, eff),
        else: :ok
    end
  end

  defp do_validate_effect({:change_life, dir, subj, amt} = eff, slots, vars)
       when dir in [:gain, :lose] do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:deal_damage, subj, amt} = eff, slots, vars) do
    with :ok <- validate_subject_expr(subj, eff, slots, vars),
         :ok <- validate_divided_or_pos_value_expr(amt, eff, slots, vars) do
      validate_divided_subject_match(subj, amt, eff)
    end
  end

  defp do_validate_effect({:deal_damage_from, src_subj, subj, amt} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(src_subj, eff, slots, vars),
         :ok <- validate_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:deal_damage_batch, pairs} = eff, slots, vars)
       when is_list(pairs) and pairs != [] do
    if List.improper?(pairs) do
      {:error, {:invalid_deal_damage_batch, eff}}
    else
      validate_list(pairs, &validate_damage_batch_entry(&1, eff, slots, vars))
    end
  end

  defp do_validate_effect({:fight, a, b} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(a, eff, slots, vars) do
      validate_object_subject_expr(b, eff, slots, vars)
    end
  end

  defp do_validate_effect({:draw_cards, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:discard_cards, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:discard_hand, subj} = eff, slots, vars) do
    validate_player_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:reveal_hand, subj} = eff, slots, vars) do
    validate_player_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:choose_exile_from_hand_and_plot, subj, filter_pred, opts} = eff,
         slots,
         vars
       )
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:up_to]
    up_to = Map.get(opts, :up_to, 1)

    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_predicate(filter_pred, eff),
         true <- extra == [] || {:error, {:unknown_choose_exile_plot_opts, extra, eff}},
         true <-
           (is_integer(up_to) and up_to > 0) ||
             {:error, {:invalid_choose_exile_plot_opts, opts, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:mill, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:scry, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:surveil, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:search_library, subj, filter_pred, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_predicate(filter_pred, eff) do
      validate_search_library_opts(opts, eff, slots, vars)
    end
  end

  defp do_validate_effect({:look_top_and_pick, subj, count, filter_pred, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_pos_value_expr(count, eff, slots, vars),
         :ok <- validate_predicate(filter_pred, eff) do
      validate_look_top_and_pick_opts(opts, eff, slots, vars)
    end
  end

  defp do_validate_effect({:create_emblem, subj, inner_ab} = eff, slots, vars)
       when is_map(inner_ab) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_ability(inner_ab)
    end
  end

  defp do_validate_effect({:attach_self, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:attach, src_subj, target_subj} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(src_subj, eff, slots, vars) do
      validate_object_subject_expr(target_subj, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:counter_unless_pays, payer_subj, costs, stack_subj} = eff,
         slots,
         vars
       ) do
    with :ok <- validate_player_subject_expr(payer_subj, eff, slots, vars),
         :ok <- validate_ward_cost_list(costs) do
      validate_object_subject_expr(stack_subj, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:create_token, subj, {:predefined, token_kind}, amt} = eff,
         slots,
         vars
       ) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         true <-
           token_kind in @predefined_tokens ||
             {:error, {:unsupported_predefined_token, token_kind, eff}} do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:create_token, subj, {:custom, spec, keywords}, amt} = eff,
         slots,
         vars
       ) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_custom_token_spec(spec, keywords, eff) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  # CR 707.2 / CR 707.9: A token copy of an object (optionally with copiable exceptions).
  defp do_validate_effect({:create_token, subj, {:copy_of, obj_subj}, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_object_subject_expr(obj_subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:create_token, subj, {:copy_of, obj_subj, exc}, amt} = eff,
         slots,
         vars
       )
       when is_map(exc) and not is_struct(exc) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         :ok <- validate_object_subject_expr(obj_subj, eff, slots, vars),
         :ok <- validate_pos_value_expr(amt, eff, slots, vars) do
      validate_copy_exceptions(exc, eff)
    end
  end

  defp do_validate_effect({:create_token, subj, spec, amt, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:tapped?]

    with true <- extra == [] || {:error, {:unknown_create_token_opts, extra, eff}},
         true <-
           is_boolean(Map.get(opts, :tapped?, false)) ||
             {:error, {:invalid_create_token_opts, opts, eff}} do
      validate_scoped_effect({:create_token, subj, spec, amt}, slots, vars)
    end
  end

  defp do_validate_effect({:investigate, subj, amt} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:become_renowned, :self}, _slots, _vars), do: :ok
  defp do_validate_effect({:unearth_return, :self}, _slots, _vars), do: :ok

  defp do_validate_effect({:proliferate}, _slots, _vars), do: :ok
  defp do_validate_effect({:station_add_charge_counters}, _slots, _vars), do: :ok

  defp do_validate_effect({:backup_resolve, n, subj} = eff, slots, vars)
       when is_integer(n) and n > 0 do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:choose_and_sacrifice, player_subj, pred, count} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_predicate(pred, eff) do
      validate_pos_value_expr(count, eff, slots, vars)
    end
  end

  defp do_validate_effect({:choose_keep_per_type_and_sacrifice, player, types} = eff, slots, vars) do
    if proper_list?(types) and types != [] and Enum.uniq(types) == types and
         Enum.all?(
           types,
           &(&1 in [:artifact, :battle, :creature, :enchantment, :land, :planeswalker])
         ) do
      validate_player_subject_expr(player, eff, slots, vars)
    else
      {:error, {:invalid_permanent_types, types, eff}}
    end
  end

  defp do_validate_effect({:choose_keep_per_type_and_sacrifice, player_subj} = eff, slots, vars) do
    validate_player_subject_expr(player_subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:exile_until, obj_subj, {:leaves_battlefield, :self}} = eff,
         slots,
         vars
       ) do
    validate_object_subject_expr(obj_subj, eff, slots, vars)
  end

  defp do_validate_effect({:win_game, player_subj} = eff, slots, vars) do
    validate_player_subject_expr(player_subj, eff, slots, vars)
  end

  defp do_validate_effect({:lose_game, player_subj} = eff, slots, vars) do
    validate_player_subject_expr(player_subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:grant_play_permission, player_subj, target_subj, opts} = eff,
         slots,
         vars
       )
       when is_map(opts) and not is_struct(opts) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_object_subject_expr(target_subj, eff, slots, vars) do
      validate_grant_play_permission_opts(opts, eff)
    end
  end

  defp do_validate_effect(
         {:choose_and_move, player_subj, from_zone, pred, dest, opts} = eff,
         slots,
         vars
       )
       when from_zone in [:your_graveyard, :your_hand, :battlefield] and is_map(opts) and
              not is_struct(opts) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_predicate(pred, eff),
         true <-
           (dest in [:hand, :battlefield, :exile] or
              (from_zone == :your_hand and dest == :library)) ||
             {:error, {:unsupported_zone_dest, dest, eff}} do
      validate_choose_and_move_opts(opts, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:look_top_and_pile_split, chooser, opp, count, opts} = eff,
         slots,
         vars
       )
       when is_map(opts) and not is_struct(opts) do
    allowed_keys = [:piles, :chosen_dest, :other_dest]
    extra = Map.keys(opts) -- allowed_keys
    piles = Map.get(opts, :piles)
    chosen_dest = Map.get(opts, :chosen_dest)
    other_dest = Map.get(opts, :other_dest)

    with :ok <- validate_player_subject_expr(chooser, eff, slots, vars),
         :ok <- validate_player_subject_expr(opp, eff, slots, vars),
         :ok <- validate_pos_value_expr(count, eff, slots, vars),
         true <- extra == [] || {:error, {:unknown_pile_split_opts, extra, eff}},
         true <-
           piles == [:face_down, :face_up] || {:error, {:invalid_pile_split_piles, piles, eff}},
         true <-
           (chosen_dest in [:hand, :graveyard] and other_dest in [:hand, :graveyard]) ||
             {:error, {:invalid_pile_split_dests, opts, eff}} do
      :ok
    end
  end

  defp do_validate_effect(
         {:reveal_until_and_move, player_subj, pred, :graveyard} = eff,
         slots,
         vars
       ) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars) do
      validate_predicate(pred, eff)
    end
  end

  defp do_validate_effect(
         {:reveal_until_and_move, player_subj, pred,
          %{match_dest: match_dest, rest_dest: rest_dest} = opts} = eff,
         slots,
         vars
       )
       when not is_struct(opts) do
    extra = Map.keys(opts) -- [:match_dest, :rest_dest]

    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_predicate(pred, eff),
         true <- extra == [] || {:error, {:unknown_reveal_until_opts, extra, eff}},
         true <-
           match_dest in [:hand, :graveyard] || {:error, {:invalid_reveal_until_dest, opts, eff}},
         true <-
           rest_dest in [:bottom_random, :graveyard] ||
             {:error, {:invalid_reveal_until_dest, opts, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:exile_top, player_subj, :all} = eff, slots, vars) do
    validate_player_subject_expr(player_subj, eff, slots, vars)
  end

  defp do_validate_effect({:exile_top, player_subj, count} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars) do
      validate_pos_value_expr(count, eff, slots, vars)
    end
  end

  defp do_validate_effect({:exile_and_suspend, subj, count} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <- (is_integer(count) and count > 0) || {:error, {:invalid_suspend_count, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:counter_and_suspend, subj, count} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <- (is_integer(count) and count > 0) || {:error, {:invalid_suspend_count, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:living_swap, card_type} = eff, _slots, _vars) do
    if card_type in [:artifact, :creature, :enchantment, :land, :planeswalker] do
      :ok
    else
      {:error, {:invalid_living_swap_type, eff}}
    end
  end

  defp do_validate_effect({:manifest, player_subj, source, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:then_put_counters]

    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_manifest_source(source, eff, slots, vars),
         true <- extra == [] || {:error, {:unknown_manifest_opts, extra, eff}} do
      validate_manifest_then_counters(Map.get(opts, :then_put_counters), eff, slots, vars)
    end
  end

  defp do_validate_effect({:manifest_dread, player_subj, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:attach_self?]
    attach? = Map.get(opts, :attach_self?, false)

    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         true <- extra == [] || {:error, {:unknown_manifest_dread_opts, extra, eff}},
         true <- is_boolean(attach?) || {:error, {:invalid_manifest_dread_opts, opts, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:cloak, player_subj, source} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars) do
      validate_manifest_source(source, eff, slots, vars)
    end
  end

  defp do_validate_effect({:cast_from_objects, player_subj, obj_subj, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    spell_filter = Map.get(opts, :spell_filter, :any)

    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_object_subject_expr(obj_subj, eff, slots, vars),
         :ok <- validate_cast_from_objects_opts(opts, eff) do
      if spell_filter == :any, do: :ok, else: validate_predicate(spell_filter, eff)
    end
  end

  defp do_validate_effect(
         {:may_pay_cost, payer_subj, costs, {:reflexive_trigger, %{effect: body_eff} = body}} =
           eff,
         slots,
         vars
       ) do
    body_targets = Map.get(body, :targets, [])

    with :ok <- validate_player_subject_expr(payer_subj, eff, slots, vars),
         :ok <- validate_optional_cost_list(costs, :reflexive),
         :ok <- validate_target_specs(body_targets),
         :ok <- validate_trigger_referents(body_targets, @no_trigger_refs, eff),
         # CR 603.12: Reflexive triggers resolve later in a fresh VM env
         # (no outer `:let` variables or trigger referents).
         :ok <- validate_effect(body_eff, slot_set(body_targets), %{}),
         :ok <- validate_divided_refs(body_eff, body_targets, eff),
         :ok <- validate_controller_slot_refs(body_eff, body_targets, eff) do
      validate_trigger_referents(body_eff, @no_trigger_refs, eff)
    end
  end

  # Only a single payer (`:controller`) can bind a single `:X` for a non-reflexive paid branch.
  defp do_validate_effect(
         {:may_pay_cost, :controller, [{:mana, %{X: 1} = mana}],
          %{if_paid: paid_op, if_not_paid: nil, bind_x?: true} = branch},
         slots,
         vars
       )
       when map_size(mana) == 1 and map_size(branch) == 3 do
    validate_scoped_effect(paid_op, slots, vars)
  end

  defp do_validate_effect(
         {:may_pay_cost, payer_subj, costs,
          %{if_paid: paid_op, if_not_paid: not_paid_op} = branch} =
           eff,
         slots,
         vars
       )
       when not is_nil(paid_op) or not is_nil(not_paid_op) do
    extra = Map.keys(branch) -- [:if_paid, :if_not_paid, :bind_players?]
    bind_flag = Map.get(branch, :bind_players?, true)

    with true <- extra == [] || {:error, {:unknown_may_pay_cost_opts, extra, eff}},
         true <- is_boolean(bind_flag) || {:error, {:invalid_may_pay_cost_bind, bind_flag, eff}},
         :ok <- validate_player_subject_expr(payer_subj, eff, slots, vars),
         :ok <- validate_optional_cost_list(costs, :branch),
         :ok <- if(is_nil(paid_op), do: :ok, else: validate_scoped_effect(paid_op, slots, vars)) do
      if(is_nil(not_paid_op), do: :ok, else: validate_scoped_effect(not_paid_op, slots, vars))
    end
  end

  # CR 118.12a / CR 101.4: Multi-alternative "unless" choice evaluated per player.
  defp do_validate_effect(
         {:unless_player_acts, player_subj,
          %{option: def_opt, kind: :lose_life, amount: amt} = def_act, alternatives} = eff,
         slots,
         vars
       )
       when is_atom(def_opt) and is_list(alternatives) and alternatives != [] do
    extra_def = Map.keys(def_act) -- [:option, :kind, :amount]

    with true <- extra_def == [] || {:error, {:invalid_unless_default, def_act, eff}},
         true <-
           not List.improper?(alternatives) ||
             {:error, {:invalid_unless_alternatives, alternatives, eff}},
         :ok <- validate_player_subject_expr(player_subj, eff, slots, vars),
         :ok <- validate_pos_value_expr(amt, eff, slots, vars),
         :ok <- validate_list(alternatives, &validate_unless_alternative(&1, eff)),
         all_opts = [def_opt | Enum.map(alternatives, & &1.option)],
         true <-
           length(Enum.uniq(all_opts)) == length(all_opts) ||
             {:error, {:duplicate_unless_options, all_opts, eff}} do
      :ok
    end
  end

  # CR 603.12: Non-cost reflexive trigger ("When you do, ...") validated in an isolated target scope.
  defp do_validate_effect(
         {:queue_reflexive_trigger, %{effect: body_eff} = body} = eff,
         _slots,
         _vars
       )
       when not is_struct(body) do
    extra = Map.keys(body) -- [:effect, :targets, :text]
    body_targets = Map.get(body, :targets, [])

    with true <- extra == [] || {:error, {:invalid_reflexive_trigger_body, body, eff}} do
      validate_reflexive_body(body_eff, body_targets)
    end
  end

  defp do_validate_effect({:retarget, obj_subj, :change_all} = eff, slots, vars) do
    validate_object_subject_expr(obj_subj, eff, slots, vars)
  end

  defp do_validate_effect({:double_power, obj_subj, dur} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(obj_subj, eff, slots, vars),
         true <- dur in @durations || {:error, {:unsupported_duration, dur, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:add_extra_phase, :combat, :after_current}, _slots, _vars), do: :ok

  defp do_validate_effect({:let, var, producer_op, body_op}, slots, vars) when is_atom(var) do
    with :ok <- validate_scoped_effect(producer_op, slots, vars) do
      validate_scoped_effect(body_op, slots, Map.put(vars, var, :events))
    end
  end

  defp do_validate_effect({:let_objects, var, subj, body_op} = eff, slots, vars)
       when is_atom(var) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars) do
      validate_scoped_effect(body_op, slots, Map.put(vars, var, :objects))
    end
  end

  defp do_validate_effect({:let_int, var, value_expr, body_op} = eff, slots, vars)
       when is_atom(var) do
    with :ok <- validate_value_expr(value_expr, eff, slots, vars) do
      validate_scoped_effect(body_op, slots, Map.put(vars, var, :int))
    end
  end

  defp do_validate_effect(:end_turn, _slots, _vars), do: :ok

  defp do_validate_effect(
         {op, chooser, victim, pred} = eff,
         slots,
         vars
       )
       when op in [:reveal_hand_and_choose_discard, :reveal_hand_and_choose_exile] do
    with :ok <- validate_player_subject_expr(chooser, eff, slots, vars),
         :ok <- validate_player_subject_expr(victim, eff, slots, vars) do
      validate_predicate(pred, eff)
    end
  end

  defp do_validate_effect({:shuffle_zone_into_library, subj, zone} = eff, slots, vars)
       when zone in [:your_graveyard, :your_hand] do
    validate_player_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:choose_and_untap, player_subj, pred, {:up_to, n}} = eff, slots, vars)
       when is_integer(n) and n > 0 do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars) do
      validate_predicate(pred, eff)
    end
  end

  defp do_validate_effect({:move_counter, from, to, kind} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(from, eff, slots, vars),
         :ok <- validate_object_subject_expr(to, eff, slots, vars) do
      if valid_permanent_counter_kind?(kind),
        do: :ok,
        else: {:error, {:unsupported_counter_kind, kind, eff}}
    end
  end

  defp do_validate_effect({:modify_counters, :add, subj, kind, amt} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <-
           valid_permanent_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, eff}},
         :ok <- validate_divided_or_pos_value_expr(amt, eff, slots, vars) do
      validate_divided_subject_match(subj, amt, eff)
    end
  end

  defp do_validate_effect({:modify_counters, :remove, subj, kind, amt} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <-
           valid_permanent_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, eff}} do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:modify_player_counters, dir, subj, kind, amt} = eff, slots, vars)
       when dir in [:add, :remove] do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars),
         true <-
           Characteristics.valid_player_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, eff}} do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp do_validate_effect({:remove_counter_if_you_do, subj, kind, n, body} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <-
           valid_permanent_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, eff}},
         true <- (is_integer(n) and n > 0) || {:error, {:non_positive_literal, n, eff}} do
      validate_scoped_effect(body, slots, vars)
    end
  end

  defp do_validate_effect({:double_counters, subj, :each} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:double_counters, subj, kind} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <-
           valid_permanent_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:destroy, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:destroy, subj, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:cant_be_regenerated?]

    with true <- extra == [] || {:error, {:unknown_destroy_opts, extra, eff}},
         true <-
           is_boolean(Map.get(opts, :cant_be_regenerated?, false)) ||
             {:error, {:invalid_destroy_opts, opts, eff}} do
      validate_object_subject_expr(subj, eff, slots, vars)
    end
  end

  defp do_validate_effect({:regenerate, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:choose_color_and_grant_protection, subj, dur} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <- dur in @durations || {:error, {:unsupported_duration, dur, eff}} do
      :ok
    end
  end

  defp do_validate_effect({:sacrifice, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:sacrifice_by, payer_subj, obj_subj} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(payer_subj, eff, slots, vars) do
      validate_object_subject_expr(obj_subj, eff, slots, vars)
    end
  end

  defp do_validate_effect({:move_zone, subj, dest, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    with :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <- dest in @zone_dests || {:error, {:unsupported_zone_dest, dest, eff}} do
      validate_move_zone_opts(dest, opts, eff, vars)
    end
  end

  defp do_validate_effect({:counter_stack_object, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:register_effect, :continuous,
          %{duration: duration, filter: {:player, who}, modifications: mods} = spec} = eff,
         slots,
         vars
       )
       when not is_struct(spec) do
    extra = Map.keys(spec) -- [:duration, :filter, :modifications]

    with true <- extra == [] || {:error, {:unknown_register_effect_keys, extra, eff}},
         true <- duration in @durations || {:error, {:unsupported_duration, duration, eff}},
         true <-
           who in [:you, :opponents, :all] || {:error, {:invalid_player_static_filter, who, eff}},
         true <-
           (proper_list?(mods) and mods != [] and Enum.all?(mods, &player_scoped_mod?/1)) ||
             {:error, {:player_continuous_requires_player_modifications, eff}},
         true <-
           not Enum.any?(mods, &match?({:rule, {:play_permission, %{filter: :affected}}}, &1)) ||
             {:error, {:affected_outside_object_continuous_effect, eff}} do
      validate_modifications(mods, eff, :effect, slots, vars)
    end
  end

  defp do_validate_effect(
         {:register_effect, :continuous,
          %{duration: duration, target: subj, modifications: mods} = spec} = eff,
         slots,
         vars
       )
       when not is_struct(spec) do
    extra = Map.keys(spec) -- [:duration, :target, :modifications]

    with true <- extra == [] || {:error, {:unknown_register_effect_keys, extra, eff}},
         true <- duration in @durations || {:error, {:unsupported_duration, duration, eff}},
         :ok <- validate_object_subject_expr(subj, eff, slots, vars),
         true <-
           (proper_list?(mods) and not Enum.any?(mods, &player_scoped_mod?/1)) ||
             {:error, {:object_continuous_forbids_player_modifications, eff}} do
      validate_modifications(mods, eff, :effect, slots, vars)
    end
  end

  defp do_validate_effect(
         {:register_effect, :continuous,
          %{duration: duration, unclaimed_next_spell_filter: pred, modifications: mods} = spec} =
           eff,
         slots,
         vars
       )
       when not is_struct(spec) do
    extra = Map.keys(spec) -- [:duration, :unclaimed_next_spell_filter, :modifications]

    with true <- extra == [] || {:error, {:unknown_register_effect_keys, extra, eff}},
         true <- duration in @durations || {:error, {:unsupported_duration, duration, eff}},
         :ok <- validate_predicate(pred, eff),
         true <-
           (proper_list?(mods) and mods != [] and not Enum.any?(mods, &player_scoped_mod?/1)) ||
             {:error, {:object_continuous_forbids_player_modifications, eff}} do
      validate_modifications(mods, eff, :effect, slots, vars)
    end
  end

  defp do_validate_effect({:cascade, subj} = eff, slots, vars) do
    validate_singular_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:register_effect, :replacement,
          %{duration: duration, affected: subj, kind: kind, pattern: pattern, modification: mod}} =
           eff,
         slots,
         vars
       ) do
    with true <- duration in @durations || {:error, {:unsupported_duration, duration, eff}},
         true <- kind in [:replacement, :prevention] || {:error, {:invalid_kind, kind, eff}},
         :ok <- validate_replacement_scope(subj, eff, slots, vars),
         :ok <- validate_replacement_pattern(pattern, eff, :floating),
         :ok <- validate_replacement_modification(mod, eff) do
      validate_replacement_pair(pattern, mod, eff)
    end
  end

  defp do_validate_effect(
         {:register_effect, :prevention,
          %{duration: duration, combat: combat, amount: amt} = spec} =
           eff,
         slots,
         vars
       ) do
    allowed = [:duration, :combat, :amount, :to, :from]
    extra = Map.keys(spec) -- allowed
    has_to? = Map.has_key?(spec, :to)
    has_from? = Map.has_key?(spec, :from)

    with true <- extra == [] || {:error, {:unknown_prevention_effect_keys, extra, eff}},
         true <- duration in @durations || {:error, {:unsupported_duration, duration, eff}},
         true <-
           combat in [:any, true, false] || {:error, {:invalid_damage_combat_flag, combat, eff}},
         true <-
           has_to? != has_from? || {:error, {:invalid_prevention_effect_party, spec, eff}},
         :ok <- validate_prevention_party(spec, eff, slots, vars) do
      validate_prevention_amount(amt, spec, eff, slots, vars)
    end
  end

  defp do_validate_effect({:sacrifice_by_controller, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  # CR 603.7: Delayed triggered abilities; each body is validated in its own
  # target scope while outer `:let_int` bindings remain available.
  defp do_validate_effect(
         {:create_delayed_trigger, %{event: :cast_spell} = spec} = eff,
         _slots,
         vars
       ) do
    int_vars = delayed_int_vars(vars, nil)

    validate_delayed_spec(spec, :cast_spell, eff, int_vars)
  end

  defp do_validate_effect(
         {:create_delayed_trigger, %{event: :dies, body: %{effect: body_eff} = body} = spec} = eff,
         slots,
         vars
       ) do
    targets = Map.get(body, :targets, [])
    base_refs = trigger_event_refs(:dies)
    tracked_subj = Map.get(spec, :tracked_subject)
    filter = Map.get(spec, :filter, :any)

    int_vars = delayed_int_vars(vars, tracked_subj)

    with :ok <-
           if(is_nil(tracked_subj),
             do: validate_predicate(filter, eff),
             else: validate_object_subject_expr(tracked_subj, eff, slots, vars)
           ),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, eff),
         true <-
           is_boolean(Map.get(spec, :once?, true)) ||
             {:error, {:invalid_delayed_trigger_once, Map.get(spec, :once?), eff}},
         true <-
           Map.get(spec, :expires, :never) in [:end_of_turn, :never] ||
             {:error, {:invalid_expiry, spec}},
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, base_refs, eff),
         :ok <- validate_effect(body_eff, slot_set(targets), int_vars),
         :ok <- validate_divided_refs(body_eff, targets, eff),
         :ok <- validate_controller_slot_refs(body_eff, targets, eff) do
      validate_trigger_referents(body_eff, triggered_eff_refs(base_refs, targets), eff)
    end
  end

  defp do_validate_effect(
         {:create_delayed_trigger,
          %{event: {:step_begins, step}, body: %{effect: body_eff} = body} = spec} = eff,
         slots,
         vars
       )
       when step in [:upkeep, :end_of_combat, :end_step, :cleanup] and
              not is_map_key(spec, :tracked_source) and not is_map_key(spec, :tracked_var) do
    targets = Map.get(body, :targets, [])
    tracked_subj = Map.get(spec, :tracked_subject)
    base_refs = trigger_event_refs({:step_begins, step})
    int_vars = delayed_int_vars(vars, tracked_subj)

    with :ok <- validate_optional_tracked_subject(tracked_subj, eff, slots, vars),
         :ok <- validate_delayed_step_opts(spec, eff),
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, base_refs, eff),
         :ok <- validate_effect(body_eff, slot_set(targets), int_vars),
         :ok <- validate_divided_refs(body_eff, targets, eff),
         :ok <- validate_controller_slot_refs(body_eff, targets, eff) do
      validate_trigger_referents(body_eff, triggered_eff_refs(base_refs, targets), eff)
    end
  end

  defp do_validate_effect(
         {:create_delayed_trigger,
          %{
            event: {:step_begins, :end_step},
            tracked_source: :triggering_move,
            body: %{effect: body_eff} = body
          } =
            spec} = eff,
         _slots,
         vars
       ) do
    targets = Map.get(body, :targets, [])
    tracked_zone = Map.get(spec, :tracked_zone)
    step_filter = Map.get(spec, :filter, :any)
    base_refs = trigger_event_refs({:step_begins, :end_step})

    int_vars = delayed_int_vars(vars, :tracked)

    with true <-
           step_filter in [nil, :any, :you, :controller, :opponent] ||
             {:error, {:invalid_delayed_step_filter, step_filter, eff}},
         true <-
           tracked_zone in [nil, :exile, :graveyard, :battlefield, :stack, :command] ||
             {:error, {:invalid_tracked_zone, tracked_zone, eff}},
         true <-
           is_boolean(Map.get(spec, :once?, true)) ||
             {:error, {:invalid_delayed_trigger_once, Map.get(spec, :once?), eff}},
         true <-
           Map.get(spec, :expires, :never) in [:end_of_turn, :never] ||
             {:error, {:invalid_expiry, spec}},
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, base_refs, eff),
         :ok <- validate_effect(body_eff, slot_set(targets), int_vars),
         :ok <- validate_divided_refs(body_eff, targets, eff),
         :ok <- validate_controller_slot_refs(body_eff, targets, eff) do
      validate_trigger_referents(body_eff, triggered_eff_refs(base_refs, targets), eff)
    end
  end

  defp do_validate_effect(
         {:create_delayed_trigger,
          %{event: {:step_begins, :end_step}, tracked_var: var, body: %{effect: body_eff} = body} =
            spec} = eff,
         _slots,
         vars
       )
       when is_atom(var) do
    targets = Map.get(body, :targets, [])
    tracked_zone = Map.get(spec, :tracked_zone)
    step_filter = Map.get(spec, :filter, :any)
    base_refs = trigger_event_refs({:step_begins, :end_step})

    int_vars = delayed_int_vars(vars, :tracked)

    with :ok <-
           (case Map.fetch(vars, var) do
              {:ok, :events} -> :ok
              {:ok, other_kind} -> {:error, {:wrong_let_var_kind, var, :events, other_kind, eff}}
              :error -> {:error, {:unbound_let_var, var, eff}}
            end),
         true <-
           step_filter in [nil, :any, :you, :controller, :opponent] ||
             {:error, {:invalid_delayed_step_filter, step_filter, eff}},
         true <-
           tracked_zone in [nil, :exile, :graveyard, :battlefield, :stack, :command] ||
             {:error, {:invalid_tracked_zone, tracked_zone, eff}},
         true <-
           Map.get(spec, :expires, :never) in [:end_of_turn, :never] ||
             {:error, {:invalid_expiry, spec}},
         true <-
           is_boolean(Map.get(spec, :once?, true)) ||
             {:error, {:invalid_delayed_trigger_once, Map.get(spec, :once?), eff}},
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, base_refs, eff),
         :ok <- validate_effect(body_eff, slot_set(targets), int_vars),
         :ok <- validate_divided_refs(body_eff, targets, eff),
         :ok <- validate_controller_slot_refs(body_eff, targets, eff) do
      validate_trigger_referents(body_eff, triggered_eff_refs(base_refs, targets), eff)
    end
  end

  # CR 106.6a / CR 605.1a: Mana production that creates a delayed trigger when spent.
  defp do_validate_effect({:add_mana_tracked, mana, mult, spec} = eff, slots, vars)
       when is_map(mana) and not is_struct(mana) do
    with true <-
           (map_size(mana) > 0 and
              Enum.all?(mana, fn {k, v} -> k in @mana_types and is_integer(v) and v > 0 end)) ||
             {:error, {:invalid_mana, mana, eff}},
         :ok <- validate_pos_value_expr(mult, eff, slots, vars) do
      validate_delayed_spec(spec, :mana_spent, eff)
    end
  end

  # CR 707.10: Copy the triggering spell, optionally N times or with new targets.
  defp do_validate_effect({:copy_spell, :triggering_object, opts} = eff, slots, vars)
       when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:new_targets?, :count]

    count_ok =
      case Map.fetch(opts, :count) do
        :error -> :ok
        {:ok, count_expr} -> validate_value_expr(count_expr, eff, slots, vars)
      end

    with true <- extra == [] || {:error, {:invalid_copy_spell_opts, opts, eff}},
         true <-
           is_boolean(Map.get(opts, :new_targets?, false)) ||
             {:error, {:invalid_copy_spell_opts, opts, eff}} do
      count_ok
    end
  end

  defp do_validate_effect({:phase_out, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({op, subj} = eff, slots, vars)
       when op in [:tap_mana_lands, :lose_unspent_mana] do
    validate_player_subject_expr(subj, eff, slots, vars)
  end

  # CR 701.26a: Tap and untap effects.
  defp do_validate_effect({:tap, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect({:untap, subj} = eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  # CR 502.3 / CR 611.2a / CR 611.2c: One-shot skip-next-untap effects.
  defp do_validate_effect({:skip_next_untap, subj, mode} = eff, slots, vars)
       when mode in [:controllers_next, :your_next] do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp do_validate_effect(
         {:skip_next_untap_mass, {:objects_in, :battlefield, pred}, :your_next},
         _slots,
         _vars
       ) do
    validate_predicate(pred)
  end

  defp do_validate_effect(
         {:skip_next_untap_mass_player, {type_pred, player_subj}} = eff,
         slots,
         vars
       ) do
    with :ok <- validate_predicate(type_pred) do
      validate_player_subject_expr(player_subj, eff, slots, vars)
    end
  end

  defp do_validate_effect({:if, cond_expr, then_op, else_op} = eff, slots, vars) do
    with :ok <- validate_cond_expr(cond_expr, eff, slots, vars),
         :ok <- validate_scoped_effect(then_op, slots, vars) do
      if(is_nil(else_op), do: :ok, else: validate_scoped_effect(else_op, slots, vars))
    end
  end

  defp do_validate_effect({:may, subj, inner} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(subj, eff, slots, vars) do
      validate_scoped_effect(inner, slots, vars)
    end
  end

  defp do_validate_effect({:seq, effects} = eff, slots, vars) when is_list(effects) do
    if effects == [] or List.improper?(effects) do
      {:error, {:invalid_seq, eff}}
    else
      validate_list(effects, &validate_scoped_effect(&1, slots, vars))
    end
  end

  defp do_validate_effect({:discard_cards_random, player_subj, count_expr} = eff, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, eff, slots, vars) do
      validate_pos_value_expr(count_expr, eff, slots, vars)
    end
  end

  defp do_validate_effect(
         {:move_random_card, :your_graveyard, pred, :hand, count_expr} = eff,
         slots,
         vars
       ) do
    with :ok <- do_validate_predicate(pred, eff, :graveyard_objects) do
      validate_pos_value_expr(count_expr, eff, slots, vars)
    end
  end

  defp do_validate_effect({:explore, target_subj, count_expr} = eff, slots, vars) do
    with :ok <- validate_object_subject_expr(target_subj, eff, slots, vars) do
      validate_pos_value_expr(count_expr, eff, slots, vars)
    end
  end

  defp do_validate_effect({:cumulative_upkeep, :self, unit_costs} = eff, _slots, _vars) do
    validate_cumulative_upkeep_cost_list(unit_costs, eff)
  end

  defp do_validate_effect({:mobilize, n}, _slots, _vars) when is_integer(n) and n > 0, do: :ok
  defp do_validate_effect({:myriad}, _slots, _vars), do: :ok
  defp do_validate_effect({:encore_create_tokens}, _slots, _vars), do: :ok
  defp do_validate_effect({:put_self_onto_bf_tapped_and_attacking}, _slots, _vars), do: :ok

  defp do_validate_effect(other, _slots, _vars), do: {:error, {:unsupported_effect, other}}

  defp validate_grant_play_permission_opts(opts, eff) do
    extra = Map.keys(opts) -- [:from, :allow_lands?, :as_adventure?, :duration, :choose]
    from = Map.get(opts, :from)
    dur = Map.get(opts, :duration, :until_end_of_turn)

    cond do
      extra != [] ->
        {:error, {:unknown_grant_play_permission_opts, extra, eff}}

      from not in [:exile, :your_graveyard] ->
        {:error, {:invalid_grant_play_permission_from, from, eff}}

      dur not in @durations ->
        {:error, {:unsupported_duration, dur, eff}}

      not grant_play_permission_bool_opts_valid?(opts) ->
        {:error, {:invalid_grant_play_permission_opts, opts, eff}}

      true ->
        validate_grant_play_permission_choose(Map.get(opts, :choose), eff)
    end
  end

  defp grant_play_permission_bool_opts_valid?(opts) do
    is_boolean(Map.get(opts, :allow_lands?, false)) and
      is_boolean(Map.get(opts, :as_adventure?, false))
  end

  defp validate_grant_play_permission_choose(nil, _eff), do: :ok
  defp validate_grant_play_permission_choose(n, _eff) when is_integer(n) and n > 0, do: :ok

  defp validate_grant_play_permission_choose(choose, eff),
    do: {:error, {:invalid_grant_play_permission_choose, choose, eff}}

  # --- Subject, value, and condition expressions ---

  @doc """
  Validates a `SubjectExpr` in either the player or object domain.

  Accepts player atoms, `{:players_matching, scope, player_cond}`, object
  atoms, declared `{:slot, id}` references, `{:controller_of | :owner_of, inner}`,
  `{:objects_in, zone, pred}`, `{:created_tokens, {:var, k}}`, `{:tracked, idx}`
  (inside delayed triggers with tracked objects), `{:linked_exiled, :self}`,
  `{:exclude_var, inner, {:var, k}}`, and `{:var, k}` bound via `:let` or
  `:let_objects`.
  """
  @spec validate_subject_expr(term(), term(), MapSet.t(atom()), map()) :: :ok | {:error, term()}
  def validate_subject_expr(expr, root \\ nil, allowed_slots \\ MapSet.new(), bound_vars \\ %{})

  def validate_subject_expr(atom, _root, _slots, _vars) when atom in @player_subject_atoms,
    do: :ok

  def validate_subject_expr(atom, _root, _slots, _vars) when atom in @object_subject_atoms,
    do: :ok

  def validate_subject_expr({:players_matching, scope, pcond}, root, _slots, _vars)
      when scope in [:opponent, :any_player] do
    validate_player_cond(pcond, root)
  end

  def validate_subject_expr({:slot, id}, root, slots, _vars) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  def validate_subject_expr({tag, inner}, root, slots, vars)
      when tag in [:controller_of, :owner_of] do
    validate_object_subject_expr(inner, root, slots, vars)
  end

  def validate_subject_expr({:objects_in, {:graveyard_of, player_subj}, pred}, root, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, root, slots, vars) do
      do_validate_predicate(pred, root, :graveyard_objects)
    end
  end

  def validate_subject_expr({:objects_in, :battlefield, pred}, root, slots, _vars) do
    with :ok <- do_validate_predicate(pred, root, :battlefield_objects) do
      validate_pred_declared_slots(pred, slots, root)
    end
  end

  def validate_subject_expr({:objects_in, {:hand_of, player_subj}, pred}, root, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, root, slots, vars) do
      validate_predicate(pred, root)
    end
  end

  def validate_subject_expr({:objects_in, zone, pred}, root, _slots, _vars)
      when zone in [:your_graveyard, :opponents_graveyards, :all_graveyards] do
    do_validate_predicate(pred, root, :graveyard_objects)
  end

  def validate_subject_expr({:objects_in, zone, pred}, root, _slots, _vars)
      when zone in [
             :your_hand,
             :opponents_hands,
             :exile,
             :battlefield_and_exile,
             :your_library,
             :stack,
             :command
           ] do
    validate_predicate(pred, root)
  end

  def validate_subject_expr({:created_tokens, {:var, k}}, root, _slots, vars) when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_subject_expr({:tracked, idx}, root, _slots, vars)
      when idx == :all or (is_integer(idx) and idx >= 0) do
    check_tracked_scope(vars, {:invalid_tracked_subject, {:tracked, idx}, root})
  end

  def validate_subject_expr({:linked_exiled, :self}, _root, _slots, _vars), do: :ok

  def validate_subject_expr({:exclude_var, inner_subj, {:var, k}}, root, slots, vars)
      when is_atom(k) do
    with :ok <- validate_object_subject_expr(inner_subj, root, slots, vars) do
      validate_object_var_ref(k, root, vars)
    end
  end

  def validate_subject_expr({:var, k}, root, _slots, vars) when is_atom(k) do
    validate_object_var_ref(k, root, vars)
  end

  def validate_subject_expr(other, root, _slots, _vars),
    do: {:error, {:unsupported_subject, other, root}}

  @doc """
  Validates a player-domain `SubjectExpr`.

  Rejects object-only subjects (such as `:self` or `{:objects_in, _, _}`),
  accepting player atoms, `{:players_matching, scope, player_cond}`, declared
  `{:slot, id}` references, and `{:controller_of | :owner_of, object_subj}`.
  """
  @spec validate_player_subject_expr(term(), term(), MapSet.t(atom()), map()) ::
          :ok | {:error, term()}
  def validate_player_subject_expr(
        expr,
        root \\ nil,
        allowed_slots \\ MapSet.new(),
        bound_vars \\ %{}
      )

  def validate_player_subject_expr(atom, _root, _slots, _vars) when atom in @player_subject_atoms,
    do: :ok

  def validate_player_subject_expr({:players_matching, scope, pcond}, root, _slots, _vars)
      when scope in [:opponent, :any_player] do
    validate_player_cond(pcond, root)
  end

  def validate_player_subject_expr({:slot, id}, root, slots, _vars) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  def validate_player_subject_expr({tag, inner}, root, slots, vars)
      when tag in [:controller_of, :owner_of] do
    validate_object_subject_expr(inner, root, slots, vars)
  end

  def validate_player_subject_expr(other, root, _slots, _vars),
    do: {:error, {:non_player_subject, other, root}}

  @doc """
  Validates an object-domain `SubjectExpr`.

  Rejects player-only subjects (such as `:controller` or `:each_opponent`),
  accepting object atoms, declared `{:slot, id}` references,
  `{:objects_in, zone, pred}`, `{:created_tokens, {:var, k}}`, delayed-trigger
  `{:tracked, idx}`, `{:linked_exiled, :self}`,
  `{:exclude_var, inner, {:var, k}}`, and `{:var, k}` bound via `:let` or
  `:let_objects`.
  """
  @spec validate_object_subject_expr(term(), term(), MapSet.t(atom()), map()) ::
          :ok | {:error, term()}
  def validate_object_subject_expr(
        expr,
        root \\ nil,
        allowed_slots \\ MapSet.new(),
        bound_vars \\ %{}
      )

  def validate_object_subject_expr(atom, _root, _slots, _vars) when atom in @object_subject_atoms,
    do: :ok

  def validate_object_subject_expr({:slot, id}, root, slots, _vars) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  def validate_object_subject_expr(
        {:objects_in, {:graveyard_of, player_subj}, pred},
        root,
        slots,
        vars
      ) do
    with :ok <- validate_player_subject_expr(player_subj, root, slots, vars) do
      do_validate_predicate(pred, root, :graveyard_objects)
    end
  end

  def validate_object_subject_expr({:objects_in, :battlefield, pred}, root, slots, _vars) do
    with :ok <- do_validate_predicate(pred, root, :battlefield_objects) do
      validate_pred_declared_slots(pred, slots, root)
    end
  end

  def validate_object_subject_expr(
        {:objects_in, {:hand_of, player_subj}, pred},
        root,
        slots,
        vars
      ) do
    with :ok <- validate_player_subject_expr(player_subj, root, slots, vars) do
      validate_predicate(pred, root)
    end
  end

  def validate_object_subject_expr({:objects_in, zone, pred}, root, _slots, _vars)
      when zone in [:your_graveyard, :opponents_graveyards, :all_graveyards] do
    do_validate_predicate(pred, root, :graveyard_objects)
  end

  def validate_object_subject_expr({:objects_in, zone, pred}, root, _slots, _vars)
      when zone in [
             :your_hand,
             :opponents_hands,
             :exile,
             :battlefield_and_exile,
             :your_library,
             :stack,
             :command
           ] do
    validate_predicate(pred, root)
  end

  def validate_object_subject_expr({:created_tokens, {:var, k}}, root, _slots, vars)
      when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_object_subject_expr({:tracked, idx}, root, _slots, vars)
      when idx == :all or (is_integer(idx) and idx >= 0) do
    check_tracked_scope(vars, {:invalid_tracked_subject, {:tracked, idx}, root})
  end

  def validate_object_subject_expr({:exclude_var, inner_subj, {:var, k}}, root, slots, vars)
      when is_atom(k) do
    with :ok <- validate_object_subject_expr(inner_subj, root, slots, vars) do
      validate_object_var_ref(k, root, vars)
    end
  end

  def validate_object_subject_expr({:linked_exiled, :self}, _root, _slots, _vars), do: :ok

  def validate_object_subject_expr({:var, k}, root, _slots, vars) when is_atom(k) do
    validate_object_var_ref(k, root, vars)
  end

  def validate_object_subject_expr(other, root, _slots, _vars),
    do: {:error, {:non_object_subject, other, root}}

  defp validate_object_var_ref(k, root, vars) do
    case Map.fetch(vars, k) do
      {:ok, kind} when kind in [:objects, :events] -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :objects, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  defp validate_singular_player_subject_expr(expr, root, slots, vars \\ %{})

  defp validate_singular_player_subject_expr(atom, _root, _slots, _vars)
       when atom in @singular_player_subject_atoms,
       do: :ok

  defp validate_singular_player_subject_expr({:slot, id}, root, slots, _vars) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  defp validate_singular_player_subject_expr({tag, inner}, root, slots, vars)
       when tag in [:controller_of, :owner_of] do
    validate_singular_object_subject_expr(inner, root, slots, vars)
  end

  defp validate_singular_player_subject_expr(other, root, _slots, _vars),
    do: {:error, {:non_singular_player_subject, other, root}}

  defp validate_singular_object_subject_expr(atom, _root, _slots, _vars)
       when atom in @object_subject_atoms,
       do: :ok

  defp validate_singular_object_subject_expr({:slot, id}, root, slots, _vars) when is_atom(id),
    do: validate_slot_ref(id, root, slots)

  defp validate_singular_object_subject_expr({:tracked, idx}, root, _slots, vars)
       when is_integer(idx) and idx >= 0 do
    check_tracked_scope(vars, {:tracked_outside_delayed_trigger, idx, root})
  end

  defp validate_singular_object_subject_expr({:var, k}, root, _slots, vars) when is_atom(k),
    do: validate_object_var_ref(k, root, vars)

  defp validate_singular_object_subject_expr(other, root, _slots, _vars),
    do: {:error, {:non_singular_object_subject, other, root}}

  @doc """
  Validates a `ValueExpr` (integer-valued IR expression).

  Accepts integer literals, `:x`, `{:entry_copy_count, id}`, unary negation,
  binary arithmetic (`:add`, `:sub`, `:mul`, `:min`, `:max`), conditional
  expressions (`{:if, cond, a, b}`), object stats and counter counts, player
  life queries, subject counts and stat aggregations (`:sum_stat`, `:max_stat`,
  `:count_distinct`, `:count_card_types`), `:let` event aggregations
  (`:count_destroyed`, `:count_moved`, `:sum_life_lost`, `:sum_excess_damage`,
  `:sum_moved_stat`), `:let_int` variable references (`{:var_int, k}`),
  turn/event counters, last-known counter counts, and cast-history queries.
  """
  @spec validate_value_expr(term(), term(), MapSet.t(atom()), map()) :: :ok | {:error, term()}
  def validate_value_expr(expr, root \\ nil, slots \\ MapSet.new(), bound_vars \\ %{})
  def validate_value_expr(n, _root, _slots, _vars) when is_integer(n), do: :ok
  def validate_value_expr({:entry_copy_count, _id}, _root, _slots, _vars), do: :ok
  def validate_value_expr(:x, _root, _slots, _vars), do: :ok

  def validate_value_expr({:neg, inner}, root, slots, vars),
    do: validate_value_expr(inner, root, slots, vars)

  def validate_value_expr({op, a, b}, root, slots, vars)
      when op in [:add, :sub, :mul, :min, :max] do
    with :ok <- validate_value_expr(a, root, slots, vars) do
      validate_value_expr(b, root, slots, vars)
    end
  end

  def validate_value_expr({:if, cond_expr, a, b}, root, slots, vars) do
    with :ok <- validate_cond_expr(cond_expr, root, slots, vars),
         :ok <- validate_value_expr(a, root, slots, vars) do
      validate_value_expr(b, root, slots, vars)
    end
  end

  def validate_value_expr({:object_stat, stat, subj}, root, slots, vars)
      when stat in [:power, :toughness, :mana_value, :color_count] do
    validate_object_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:object_stat, {:counters, kind}, subj}, root, slots, vars) do
    with true <-
           valid_permanent_counter_kind?(kind) ||
             {:error, {:unsupported_counter_kind, kind, root}} do
      validate_object_subject_expr(subj, root, slots, vars)
    end
  end

  def validate_value_expr({tag, subj}, root, slots, vars)
      when tag in [:life_total, :starting_life, :life_gained_this_turn] do
    validate_singular_player_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:count, subj}, root, slots, vars) do
    validate_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:sum_stat, stat, subj}, root, slots, vars)
      when stat in [:power, :toughness] do
    validate_object_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:max_stat, stat, subj}, root, slots, vars)
      when stat in [:power, :toughness] do
    validate_object_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:count_destroyed, {:var, k}, pred}, root, _slots, vars)
      when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> validate_predicate(pred, root)
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:count_moved, {:var, k}, pred, dest}, root, _slots, vars)
      when is_atom(k) and dest in [:graveyard, :exile, :hand, :battlefield] do
    case Map.fetch(vars, k) do
      {:ok, :events} -> validate_predicate(pred, root)
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:sum_life_lost, {:var, k}}, root, _slots, vars) when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:sum_excess_damage, {:var, k}}, root, _slots, vars) when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:sum_moved_stat, {:var, k}, stat}, root, _slots, vars)
      when is_atom(k) and stat in [:power, :toughness] do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:count_distinct, key, subj}, root, slots, vars)
      when key in [:mana_value, :name] do
    validate_object_subject_expr(subj, root, slots, vars)
  end

  def validate_value_expr({:count_card_types, scope}, _root, _slots, _vars)
      when scope in [:all_graveyards, :your_graveyard, :opponents_graveyards],
      do: :ok

  def validate_value_expr(:ability_resolution_count_this_turn, _root, _slots, _vars), do: :ok
  def validate_value_expr(:source_blocker_count, _root, _slots, _vars), do: :ok
  def validate_value_expr(:convoked_count, _root, _slots, _vars), do: :ok
  def validate_value_expr(:snow_mana_spent, _root, _slots, _vars), do: :ok
  def validate_value_expr(:triggering_damage_amount, _root, _slots, _vars), do: :ok
  def validate_value_expr(:triggering_life_amount, _root, _slots, _vars), do: :ok
  def validate_value_expr(:triggering_event_amount, _root, _slots, _vars), do: :ok

  def validate_value_expr({:lki_counter_count, :self, kind}, root, _slots, _vars)
      when is_binary(kind) do
    if valid_permanent_counter_kind?(kind),
      do: :ok,
      else: {:error, {:unsupported_counter_kind, kind, root}}
  end

  def validate_value_expr({:var_int, k}, root, _slots, vars) when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :int} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :int, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_value_expr({:spells_cast_before_this_turn, :any_player, pred}, root, _slots, _vars) do
    validate_predicate(pred, root)
  end

  def validate_value_expr({:spells_cast_before_this_turn, player_subj, pred}, root, slots, vars) do
    with :ok <- validate_player_subject_expr(player_subj, root, slots, vars) do
      validate_predicate(pred, root)
    end
  end

  def validate_value_expr(other, root, _slots, _vars),
    do: {:error, {:unsupported_value_expr, other, root}}

  @doc """
  Validates a `CondExpr` (boolean IR expression, or `nil` for an absent
  optional condition).

  Accepts boolean literals, cast/cost predicates (`:paid_cost?`, `:was_cast`,
  `:was_cast_from_hand`, `:was_foretold?`, `:mana_spent_to_cast`,
  `:cast_from_zone`, `:is_suspended`), turn-timing predicates, numeric
  comparisons (`{:cmp, op, a, b}`), boolean connectives (`:and`, `:or`, `:not`),
  turn-history and player checks, live and last-known object matches
  (`:exists`, `:matches`, `:lki_matches`, `:targets_match`, `:evolve_larger`,
  `:not_renowned`), and `:let` event predicates (`:moved_matches?`,
  `:player_sacrificed?`).
  """
  @spec validate_cond_expr(term(), term(), MapSet.t(atom()), map()) :: :ok | {:error, term()}
  def validate_cond_expr(expr, root \\ nil, slots \\ MapSet.new(), bound_vars \\ %{})
  def validate_cond_expr(nil, _root, _slots, _vars), do: :ok
  def validate_cond_expr(b, _root, _slots, _vars) when is_boolean(b), do: :ok
  def validate_cond_expr({:paid_cost?, :kicker}, _root, _slots, _vars), do: :ok

  def validate_cond_expr({:paid_cost?, :kicker, subj}, root, slots, vars) do
    validate_object_subject_expr(subj, root, slots, vars)
  end

  def validate_cond_expr(:was_cast, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:was_cast_from_hand, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:was_foretold?, _root, _slots, _vars), do: :ok

  def validate_cond_expr({:mana_spent_to_cast, type}, _root, _slots, _vars)
      when type in [:W, :U, :B, :R, :G, :C],
      do: :ok

  def validate_cond_expr({:cast_from_zone, :exile}, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:is_suspended, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:during_your_turn, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:during_your_upkeep, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:before_your_attackers, _root, _slots, _vars), do: :ok

  def validate_cond_expr({:cmp, op, a, b}, root, slots, vars) when op in @cmp_ops do
    with :ok <- validate_value_expr(a, root, slots, vars) do
      validate_value_expr(b, root, slots, vars)
    end
  end

  def validate_cond_expr({comb, list}, root, slots, vars)
      when comb in [:and, :or] and is_list(list) do
    if List.improper?(list),
      do: {:error, {:unsupported_cond_expr, {comb, list}, root}},
      else: validate_list(list, &validate_cond_expr(&1, root, slots, vars))
  end

  def validate_cond_expr({:not, inner}, root, slots, vars),
    do: validate_cond_expr(inner, root, slots, vars)

  def validate_cond_expr({:attacked_this_turn, subj}, root, slots, vars) do
    validate_player_subject_expr(subj, root, slots, vars)
  end

  def validate_cond_expr({:lost_life_this_turn, subj}, root, slots, vars) do
    validate_player_subject_expr(subj, root, slots, vars)
  end

  def validate_cond_expr(:permanent_left_under_your_control, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:creature_died_this_turn, _root, _slots, _vars), do: :ok
  def validate_cond_expr(:any_opponent_has_no_cards_in_hand, _root, _slots, _vars), do: :ok

  def validate_cond_expr({:any_player_satisfies, scope, pcond}, root, _slots, _vars)
      when scope in [:opponent, :any_player] do
    validate_player_cond(pcond, root)
  end

  def validate_cond_expr(:came_under_control_since_last_upkeep, _root, _slots, _vars), do: :ok

  def validate_cond_expr({:exists, subj}, root, slots, vars) do
    validate_subject_expr(subj, root, slots, vars)
  end

  # CR 608.2h / CR 611.3a: Live-object characteristic or status test
  # (for example, "as long as it's attacking" or "if that creature is a Cat").
  def validate_cond_expr({:matches, subj, pred}, root, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, root, slots, vars) do
      validate_predicate(pred, root)
    end
  end

  def validate_cond_expr(expr, _root, _slots, _vars) when expr in [:evolve_larger, :not_renowned],
    do: :ok

  # CR 603.10a: Test of an object's last-known characteristics (`:self` or `:triggering_object`).
  def validate_cond_expr({:lki_matches, subj, pred}, root, slots, vars) do
    with :ok <- validate_object_subject_expr(subj, root, slots, vars) do
      validate_predicate(pred, root)
    end
  end

  def validate_cond_expr({:targets_match, pred}, root, _slots, _vars),
    do: validate_predicate(pred, root)

  def validate_cond_expr({:moved_matches?, {:var, k}, pred, when_tag}, root, _slots, vars)
      when is_atom(k) and when_tag in [:before, :after] do
    case Map.fetch(vars, k) do
      {:ok, :events} -> validate_predicate(pred, root)
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_cond_expr({:player_sacrificed?, {:var, k}, player_subj}, root, slots, vars)
      when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> validate_player_subject_expr(player_subj, root, slots, vars)
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, root}}
      :error -> {:error, {:unbound_let_var, k, root}}
    end
  end

  def validate_cond_expr(other, root, _slots, _vars),
    do: {:error, {:unsupported_cond_expr, other, root}}

  defp validate_player_cond({:life_cmp, op, n}, _root)
       when op in @cmp_ops and is_integer(n) and n >= 0,
       do: :ok

  defp validate_player_cond({:player_counter_cmp, kind, op, n}, _root)
       when is_binary(kind) and op in @cmp_ops and is_integer(n) and n >= 0,
       do: :ok

  defp validate_player_cond({:zone_count_cmp, zone, op, n}, _root)
       when zone in [:hand, :graveyard] and op in @cmp_ops and is_integer(n) and n >= 0,
       do: :ok

  defp validate_player_cond({:controls_count_cmp, pred, op, n}, root)
       when op in @cmp_ops and is_integer(n) and n >= 0 do
    validate_predicate(pred, root)
  end

  defp validate_player_cond({:controls_more_than_controller, pred}, root) do
    validate_predicate(pred, root)
  end

  defp validate_player_cond(atom, _root)
       when atom in [
              :more_life_than_controller,
              :more_cards_in_hand_than_controller,
              :discarded_card_this_turn,
              :lost_life_this_turn,
              :dealt_damage_this_turn
            ],
       do: :ok

  defp validate_player_cond(other, root),
    do: {:error, {:unsupported_player_cond, other, root}}

  # --- Target, modification, and trigger helpers ---

  defp validate_slot_ref(id, root, slots) do
    cond do
      id not in TargetSpec.slot_ids() ->
        {:error, {:invalid_target_slot_id, id, root}}

      not MapSet.member?(slots, id) ->
        {:error, {:undeclared_target_slot, id, root}}

      true ->
        :ok
    end
  end

  defp validate_target_count(n, _spec) when is_integer(n) and n > 0, do: :ok
  defp validate_target_count({:up_to, n}, _spec) when is_integer(n) and n > 0, do: :ok

  defp validate_target_count({:range, min_n, :infinity}, _spec)
       when is_integer(min_n) and min_n >= 0,
       do: :ok

  defp validate_target_count({:range, min_n, max_n}, _spec)
       when is_integer(min_n) and is_integer(max_n) and min_n >= 0 and max_n >= min_n and
              max_n > 0,
       do: :ok

  defp validate_target_count({:if_kicked, 0, 0} = other, spec),
    do: {:error, {:invalid_target_count, other, spec}}

  defp validate_target_count({:if_kicked, kicked_c, base_c}, spec) do
    with :ok <- validate_kicker_target_count(kicked_c, spec) do
      validate_kicker_target_count(base_c, spec)
    end
  end

  defp validate_target_count(other, spec), do: {:error, {:invalid_target_count, other, spec}}

  defp validate_kicker_target_count(0, _spec), do: :ok
  defp validate_kicker_target_count(c, spec), do: validate_target_count(c, spec)

  defp validate_modifications(mods, root, scope, slots, vars \\ %{})

  defp validate_modifications(mods, root, scope, slots, vars) when is_list(mods) and mods != [] do
    if List.improper?(mods) do
      {:error, {:invalid_modifications, mods, root}}
    else
      validate_list(mods, &validate_modification_with_vars(&1, scope, slots, vars))
    end
  end

  defp validate_modifications(other, root, _scope, _slots, _vars),
    do: {:error, {:invalid_modifications, other, root}}

  defp validate_modification_with_vars(
         {:layer7c, {:modify_pt, {dp, dt}}} = mod,
         :effect,
         slots,
         vars
       )
       when not is_integer(dp) or not is_integer(dt) do
    with :ok <- validate_value_expr(dp, mod, slots, vars) do
      validate_value_expr(dt, mod, slots, vars)
    end
  end

  defp validate_modification_with_vars(
         {:layer2, {:set_controller, subj}} = mod,
         :effect,
         slots,
         vars
       )
       when not is_atom(subj) and not (is_tuple(subj) and elem(subj, 0) in [:player, :slot]) do
    case validate_singular_player_subject_expr(subj, mod, slots, vars) do
      :ok -> :ok
      {:error, _} -> {:error, {:unsupported_modification, mod}}
    end
  end

  defp validate_modification_with_vars(mod, scope, slots, _vars) do
    validate_modification(mod, scope, slots)
  end

  defp slot_set(targets) when is_list(targets) do
    MapSet.new(targets, & &1.id)
  end

  defp normalize_slot_set(%MapSet{} = s), do: s
  defp normalize_slot_set(list) when is_list(list), do: MapSet.new(list)

  defp trigger_event_includes?({:any_of, events}, target) when is_list(events),
    do: target in events

  defp trigger_event_includes?(event, target), do: event == target

  defp validate_trigger_event({:any_of, events}) when is_list(events) and length(events) >= 2 do
    if List.improper?(events) or length(Enum.uniq(events)) != length(events) or
         :state_trigger in events do
      {:error, {:invalid_trigger_event_list, events}}
    else
      with :ok <- validate_list(events, &validate_base_trigger_event/1),
           do: Preme.Triggers.Definition.validate(events)
    end
  end

  defp validate_trigger_event(event), do: validate_base_trigger_event(event)

  @base_trigger_events TriggerReferences.base_events()
  defp validate_base_trigger_event(ev) when ev in @base_trigger_events, do: :ok

  defp validate_base_trigger_event({:step_begins, step}) when step in @step_trigger_steps, do: :ok

  defp validate_base_trigger_event({:nth_card_drawn, n}) when is_integer(n) and n >= 1, do: :ok

  defp validate_base_trigger_event({:attacks_with_count, n}) when is_integer(n) and n >= 1,
    do: :ok

  defp validate_base_trigger_event({:damage, _} = event),
    do: Preme.IR.DamageTrigger.validate(event)

  defp validate_base_trigger_event(other), do: {:error, {:unsupported_trigger_event, other}}

  defp validate_trigger_filter(filter, _root)
       when filter in [:self, :controller, :opponent, :any],
       do: :ok

  defp validate_trigger_filter({:predicate, pred}, root),
    do: do_validate_predicate(pred, root, :trigger_filter)

  defp validate_trigger_filter(other, _root), do: {:error, {:unsupported_trigger_filter, other}}

  defp validate_trigger_event_filter_compat({:any_of, events}, filter) do
    validate_list(events, &validate_trigger_event_filter_compat(&1, filter))
  end

  defp validate_trigger_event_filter_compat(:enters_battlefield, :self), do: :ok
  defp validate_trigger_event_filter_compat(:enters_battlefield, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:dies, :self), do: :ok
  defp validate_trigger_event_filter_compat(:dies, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:leaves_battlefield, :self), do: :ok
  defp validate_trigger_event_filter_compat(:leaves_battlefield, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:sacrificed, :self), do: :ok
  defp validate_trigger_event_filter_compat(:sacrificed, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:sacrificed_batch, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:state_trigger, :self), do: :ok
  defp validate_trigger_event_filter_compat(:attacks, :self), do: :ok
  defp validate_trigger_event_filter_compat(:attacks, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:attacks_alone, :self), do: :ok
  defp validate_trigger_event_filter_compat(:attacks_alone, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:blocks, :self), do: :ok
  defp validate_trigger_event_filter_compat(:blocks, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_blocked, :self), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_blocked, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:blocks_creature, :self), do: :ok
  defp validate_trigger_event_filter_compat(:blocks_creature, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_blocked_by, :self), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_blocked_by, {:predicate, _}), do: :ok

  defp validate_trigger_event_filter_compat(:activates_nonmana_ability, :any), do: :ok

  defp validate_trigger_event_filter_compat(:cast_spell, :self), do: :ok
  defp validate_trigger_event_filter_compat(:cast_spell, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:cast_spell, :any), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_targeted, :self), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_targeted, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_tapped, :self), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_tapped, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_untapped, :self), do: :ok
  defp validate_trigger_event_filter_compat(:becomes_untapped, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:counters_put, :self), do: :ok
  defp validate_trigger_event_filter_compat(:counters_put, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:player_counters_added, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:player_counters_added, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:player_counters_added, :any), do: :ok
  defp validate_trigger_event_filter_compat(:explores, :self), do: :ok
  defp validate_trigger_event_filter_compat(:explores, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:discards_card, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:discards_card, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:discards_card, :any), do: :ok
  defp validate_trigger_event_filter_compat(:cycled, :self), do: :ok
  defp validate_trigger_event_filter_compat(:cycled, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:cycled, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:cycled, :any), do: :ok
  defp validate_trigger_event_filter_compat(:turned_face_up, :self), do: :ok
  defp validate_trigger_event_filter_compat(:turned_face_up, {:predicate, _}), do: :ok
  defp validate_trigger_event_filter_compat(:became_plotted, :self), do: :ok
  defp validate_trigger_event_filter_compat(:foretold, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:foretold, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:foretold, :any), do: :ok
  defp validate_trigger_event_filter_compat(:investigate, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:investigate, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:investigate, :any), do: :ok
  defp validate_trigger_event_filter_compat(:time_counter_removed, :self), do: :ok
  defp validate_trigger_event_filter_compat(:last_time_counter_removed, :self), do: :ok
  defp validate_trigger_event_filter_compat(:life_gained, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:life_gained, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:life_gained, :any), do: :ok
  defp validate_trigger_event_filter_compat(:life_lost, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:life_lost, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:life_lost, :any), do: :ok
  defp validate_trigger_event_filter_compat(:draws_card, :opponent), do: :ok
  defp validate_trigger_event_filter_compat(:draws_card, :controller), do: :ok
  defp validate_trigger_event_filter_compat(:draws_card, :any), do: :ok

  defp validate_trigger_event_filter_compat({:attacks_with_count, _}, :controller), do: :ok
  defp validate_trigger_event_filter_compat({:step_begins, _}, :controller), do: :ok
  defp validate_trigger_event_filter_compat({:step_begins, _}, :opponent), do: :ok
  defp validate_trigger_event_filter_compat({:step_begins, _}, :any), do: :ok
  defp validate_trigger_event_filter_compat({:nth_card_drawn, _}, :opponent), do: :ok
  defp validate_trigger_event_filter_compat({:nth_card_drawn, _}, :controller), do: :ok
  defp validate_trigger_event_filter_compat({:nth_card_drawn, _}, :any), do: :ok

  defp validate_trigger_event_filter_compat({:damage, _} = event, filter),
    do: Preme.IR.DamageTrigger.validate_filter(event, filter)

  defp validate_trigger_event_filter_compat(event, filter),
    do: {:error, {:incompatible_trigger_filter, event, filter}}

  defp validate_modes(modes, mode_count, base_refs, root) do
    allow_repeat? = Map.get(root, :allow_repeat_modes?, false)
    unique_modes? = Map.get(root, :unique_modes_per_object?, false)

    cond do
      List.improper?(modes) or length(modes) < 2 ->
        {:error, {:invalid_modes_list, modes, root}}

      not is_boolean(allow_repeat?) ->
        {:error, {:invalid_allow_repeat_modes, allow_repeat?, root}}

      allow_repeat? and unique_modes? ->
        {:error, {:conflicting_modal_options, root}}

      not valid_mode_count?(mode_count, length(modes), allow_repeat?) ->
        {:error, {:invalid_mode_count, mode_count, root}}

      true ->
        validate_mode_entries(modes, mode_count, base_refs, root)
    end
  end

  defp validate_mode_entries(modes, mode_count, base_refs, root) do
    expected_ids = Enum.to_list(1..length(modes))

    actual_ids =
      Enum.map(modes, fn
        %ModeSpec{id: id} -> id
        _ -> nil
      end)

    if actual_ids != expected_ids do
      {:error, {:invalid_mode_ids, actual_ids, root}}
    else
      with :ok <- validate_modal_target_budget(modes, mode_count, root) do
        validate_list(modes, &validate_mode_spec(&1, base_refs, root))
      end
    end
  end

  @doc """
  Validates that all `:spell` abilities on a card face fit within
  `length(Preme.TargetSpec.slot_ids())` positional target slots in the worst
  case, and that at most one modal `:spell` ability appears on the face.

  Aura `:enchant` abilities use a dedicated `:enchant` slot outside
  `Preme.TargetSpec.slot_ids/0` and are not counted against this budget.
  Expects modal abilities' `:modes` entries to be `%Preme.ModeSpec{}` structs
  (normally called after per-ability `validate_ability/2`).
  """
  @spec validate_spell_target_budget([map()]) :: :ok | {:error, term()}
  def validate_spell_target_budget(abilities) when is_list(abilities) do
    max_slots = length(TargetSpec.slot_ids())
    spell_abs = Enum.filter(abilities, &(is_map(&1) and Map.get(&1, :kind) == :spell))
    {modal_abs, non_modal_abs} = Enum.split_with(spell_abs, &(Map.get(&1, :modes, []) != []))

    if length(modal_abs) > 1 do
      {:error, {:multiple_modal_spell_abilities, length(modal_abs)}}
    else
      non_modal_slots =
        Enum.reduce(non_modal_abs, 0, fn ab, acc ->
          acc + list_target_count(Map.get(ab, :targets, []))
        end)

      modal_slots =
        case modal_abs do
          [modal_ab] ->
            worst_modal_target_count(modal_ab.modes, Map.get(modal_ab, :mode_count), modal_ab)

          [] ->
            0
        end

      worst_total = non_modal_slots + modal_slots

      if worst_total <= max_slots do
        :ok
      else
        {:error, {:too_many_spell_targets, worst_total}}
      end
    end
  end

  defp validate_modal_target_budget(modes, mode_count, root) do
    max_slots = length(TargetSpec.slot_ids())

    with :ok <- validate_no_unsupported_modal_target_fields(root) do
      worst_total = worst_modal_target_count(modes, mode_count, root)

      if worst_total <= max_slots do
        :ok
      else
        {:error, {:too_many_modal_targets, worst_total, root}}
      end
    end
  end

  # Modal abilities carry targets strictly inside their `%ModeSpec{targets: ...}`
  # entries; multi-paragraph modal spells represent prefix/suffix paragraphs as
  # separate `:spell` abilities, and Auras use `kind: :enchant`.
  defp validate_no_unsupported_modal_target_fields(root) do
    phantom_keys =
      Enum.filter(
        [:prefix_targets, :suffix_targets, :aura?, :enchant_target?, :aura_target],
        &Map.has_key?(root, &1)
      )

    non_empty_targets? =
      case Map.get(root, :targets) do
        nil -> false
        [] -> false
        _ -> true
      end

    bad_fields = if non_empty_targets?, do: [:targets | phantom_keys], else: phantom_keys

    if bad_fields == [] do
      :ok
    else
      {:error, {:unsupported_modal_target_fields, bad_fields, root}}
    end
  end

  defp list_target_count(ts) when is_list(ts), do: length(ts)
  defp list_target_count(_), do: 0

  defp worst_modal_target_count(modes, mode_count, root) do
    counts =
      Enum.map(modes, fn %ModeSpec{targets: ts} -> list_target_count(ts) end)

    max_pick = max_mode_picks(mode_count, length(modes))

    if Map.get(root, :allow_repeat_modes?, false) do
      max_pick * Enum.max(counts, fn -> 0 end)
    else
      counts |> Enum.sort(:desc) |> Enum.take(max_pick) |> Enum.sum()
    end
  end

  defp max_mode_picks(nil, _len), do: 1
  defp max_mode_picks(n, _len) when is_integer(n), do: n
  defp max_mode_picks({:up_to, n}, _len) when is_integer(n), do: n
  defp max_mode_picks({:range, _lo, hi}, _len) when is_integer(hi), do: hi
  defp max_mode_picks(_, len), do: len

  defp valid_mode_count?(nil, _len, _allow_repeat?), do: true
  defp valid_mode_count?(n, _len, true) when is_integer(n) and n >= 1, do: true
  defp valid_mode_count?({:up_to, n}, _len, true) when is_integer(n) and n >= 1, do: true

  defp valid_mode_count?({:range, min_n, max_n}, _len, true)
       when is_integer(min_n) and is_integer(max_n) and min_n >= 1 and max_n >= min_n,
       do: true

  defp valid_mode_count?(n, len, false) when is_integer(n) and n >= 1 and n <= len, do: true

  defp valid_mode_count?({:up_to, n}, len, false) when is_integer(n) and n >= 1 and n <= len,
    do: true

  defp valid_mode_count?({:range, min_n, max_n}, len, false)
       when is_integer(min_n) and is_integer(max_n) and min_n >= 1 and max_n >= min_n and
              max_n <= len,
       do: true

  defp valid_mode_count?(_, _, _), do: false

  defp validate_replacement_transform([_ | _] = parts, root),
    do: validate_list(parts, &validate_entry_part(&1, root))

  defp validate_replacement_transform({:optional, cost, yes, no}, root)
       when is_list(yes) and is_list(no) do
    with :ok <- validate_entry_decision(cost, root),
         :ok <- validate_list(yes, &validate_entry_part(&1, root)) do
      validate_list(no, &validate_entry_part(&1, root))
    end
  end

  defp validate_replacement_transform({:devour, n}, _root) when is_integer(n) and n > 0, do: :ok

  defp validate_replacement_transform({:look_hand_and_choose_name, pred}, root) do
    validate_predicate(pred, root)
  end

  defp validate_replacement_transform({:enter_as_copy, filter_pred, exc, cond_expr}, root)
       when is_map(exc) and not is_struct(exc) do
    with :ok <- validate_predicate(filter_pred, root),
         :ok <- validate_copy_exceptions(exc, root) do
      validate_cond_expr(cond_expr, root)
    end
  end

  defp validate_replacement_transform(other, root),
    do: {:error, {:unsupported_replacement_transform, other, root}}

  defp validate_entry_decision(choice, _) when choice in [:riot, :unleash], do: :ok
  defp validate_entry_decision({:pay_life, n}, _) when is_integer(n) and n > 0, do: :ok
  defp validate_entry_decision({:return, pred}, root), do: validate_predicate(pred, root)
  defp validate_entry_decision({:reveal, pred, nil}, root), do: validate_predicate(pred, root)

  defp validate_entry_decision({:reveal, pred, control}, root) do
    with :ok <- validate_predicate(pred, root), do: validate_predicate(control, root)
  end

  defp validate_entry_decision(other, root),
    do: {:error, {:unsupported_replacement_transform, other, root}}

  defp validate_entry_part(:tapped, _), do: :ok
  defp validate_entry_part({:grant, :haste}, _), do: :ok
  defp validate_entry_part({:choose, kind}, _) when kind in [:creature_type, :color], do: :ok
  defp validate_entry_part({:counters, :sunburst, :colors_spent}, %{applies_to: :self}), do: :ok

  defp validate_entry_part({:counters, kind, count}, root),
    do: validate_entry_counters(kind, count, root)

  defp validate_entry_part(other, root),
    do: {:error, {:unsupported_replacement_transform, other, root}}

  defp validate_entry_counters(kind, count, root) do
    cond do
      not valid_permanent_counter_kind?(kind) -> {:error, {:unsupported_counter_kind, kind, root}}
      is_integer(count) and count <= 0 -> {:error, {:non_positive_literal, count, root}}
      match?(%{event: :turned_face_up}, root) -> validate_value_expr(count, root, MapSet.new())
      count == :colors_spent -> :ok
      match?({:bloodthirst, n} when n == :x or (is_integer(n) and n > 0), count) -> :ok
      true -> validate_value_expr(count, root, MapSet.new())
    end
  end

  defp validate_add_mana_choice_opts(opts, eff) do
    extra = Map.keys(opts) -- [:only_for, :persist_until_eot?, :any_combination?]
    persist? = Map.get(opts, :persist_until_eot?, false)
    any_combo? = Map.get(opts, :any_combination?, false)
    non_empty? = Map.has_key?(opts, :only_for) or persist? or any_combo?

    cond do
      extra != [] ->
        {:error, {:unknown_add_mana_opts, extra, eff}}

      not (is_boolean(persist?) and is_boolean(any_combo?)) ->
        {:error, {:invalid_add_mana_opts, opts, eff}}

      not non_empty? ->
        {:error, {:empty_add_mana_opts, opts, eff}}

      true ->
        :ok
    end
  end

  defp validate_cast_from_objects_opts(opts, eff) do
    extra =
      Map.keys(opts) --
        [:without_paying?, :any_number?, :from_zone, :max_casts, :spell_filter, :max_mana_value]

    cond do
      extra != [] ->
        {:error, {:unknown_cast_from_objects_opts, extra, eff}}

      not valid_cast_from_objects_flags?(opts) ->
        {:error, {:invalid_cast_from_objects_opts, opts, eff}}

      not valid_cast_from_objects_bounds?(opts) ->
        {:error, {:invalid_cast_from_objects_opts, opts, eff}}

      true ->
        :ok
    end
  end

  defp valid_cast_from_objects_flags?(opts) do
    Map.get(opts, :without_paying?, false) == true and
      is_boolean(Map.get(opts, :any_number?, true)) and
      Map.get(opts, :from_zone, :exile) in [:exile, :hand]
  end

  defp valid_cast_from_objects_bounds?(opts) do
    max_casts = Map.get(opts, :max_casts, :any)
    max_mv = Map.get(opts, :max_mana_value, nil)

    (max_casts == :any or (is_integer(max_casts) and max_casts > 0)) and
      (is_nil(max_mv) or max_mv == :x or (is_integer(max_mv) and max_mv >= 0))
  end

  @copy_exception_keys [
    :add_types,
    :replace_types,
    :add_supertypes,
    :remove_supertypes,
    :nonlegendary?,
    :add_subtypes,
    :set_pt,
    :add_keywords,
    :add_abilities
  ]

  defp validate_copy_exceptions(exc, root) do
    extra = Map.keys(exc) -- @copy_exception_keys

    with true <- extra == [] || {:error, {:unknown_copy_exception_keys, extra, root}},
         :ok <- validate_copy_exception_types(exc, root),
         :ok <- validate_copy_exception_supertypes(exc, root),
         :ok <- validate_copy_exception_pt_and_subtypes(exc, root) do
      validate_copy_exception_keywords_and_abilities(exc, root)
    end
  end

  defp validate_copy_exception_types(exc, root) do
    add_types = Map.get(exc, :add_types, [])
    replace_types = Map.get(exc, :replace_types, [])

    cond do
      not (proper_list?(add_types) and Enum.all?(add_types, &(&1 in @card_types))) ->
        {:error, {:invalid_copy_exception_types, add_types, root}}

      not (proper_list?(replace_types) and Enum.all?(replace_types, &(&1 in @card_types))) ->
        {:error, {:invalid_copy_exception_types, replace_types, root}}

      true ->
        :ok
    end
  end

  defp validate_copy_exception_supertypes(exc, root) do
    add_sus = Map.get(exc, :add_supertypes, [])
    rem_sus = Map.get(exc, :remove_supertypes, [])
    nonleg? = Map.get(exc, :nonlegendary?, false)

    cond do
      not (proper_list?(add_sus) and Enum.all?(add_sus, &(&1 in @supertypes))) ->
        {:error, {:invalid_copy_exception_supertypes, add_sus, root}}

      not (proper_list?(rem_sus) and Enum.all?(rem_sus, &(&1 in @supertypes))) ->
        {:error, {:invalid_copy_exception_supertypes, rem_sus, root}}

      not is_boolean(nonleg?) ->
        {:error, {:invalid_copy_exception_nonlegendary, nonleg?, root}}

      true ->
        :ok
    end
  end

  defp validate_copy_exception_pt_and_subtypes(exc, root) do
    set_pt = Map.get(exc, :set_pt)
    subtypes = Map.get(exc, :add_subtypes, [])

    cond do
      not valid_copy_exception_pt?(set_pt) ->
        {:error, {:invalid_copy_exception_pt, set_pt, root}}

      not valid_copy_exception_subtypes?(subtypes) ->
        {:error, {:invalid_copy_exception_subtypes, subtypes, root}}

      true ->
        :ok
    end
  end

  defp valid_copy_exception_pt?(nil), do: true

  defp valid_copy_exception_pt?({p, t}) when is_integer(p) and is_integer(t),
    do: p >= 0 and t >= 0

  defp valid_copy_exception_pt?(_), do: false

  defp valid_copy_exception_subtypes?(subtypes) do
    proper_list?(subtypes) and Enum.all?(subtypes, &(is_binary(&1) and byte_size(&1) > 0))
  end

  defp validate_copy_exception_keywords_and_abilities(exc, root) do
    keywords = Map.get(exc, :add_keywords, [])
    abilities = Map.get(exc, :add_abilities, [])

    with :ok <-
           if(proper_list?(keywords),
             do: validate_list(keywords, &validate_keyword/1),
             else: {:error, {:invalid_copy_exception_keywords, keywords, root}}
           ),
         true <-
           proper_list?(abilities) ||
             {:error, {:invalid_copy_exception_abilities, abilities, root}} do
      validate_copy_exception_abilities(abilities, root)
    end
  end

  # A delayed trigger's body is validated against its triggering event's referents:
  #   - `:cast_spell` yields `:triggering_object`, `:triggering_player`, and `cast_seq`
  #   - `:mana_spent` yields only `:triggering_object` (the spell paid for with that mana)
  defp validate_delayed_spec(spec, event_kind, root, int_vars \\ %{})

  defp validate_delayed_spec(
         %{filter: filter, body: %{effect: effect} = body} = spec,
         :cast_spell,
         root,
         int_vars
       ) do
    targets = Map.get(body, :targets, [])
    base_refs = trigger_event_refs(:cast_spell)

    with :ok <- validate_predicate(filter, root),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, root),
         true <-
           is_boolean(Map.get(spec, :once?, true)) ||
             {:error, {:invalid_delayed_trigger_once, Map.get(spec, :once?), root}},
         true <-
           Map.get(spec, :expires, :never) in [:end_of_turn, :never] ||
             {:error, {:invalid_expiry, spec}},
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, base_refs, root),
         :ok <- validate_effect(effect, slot_set(targets), int_vars),
         :ok <- validate_divided_refs(effect, targets, root),
         :ok <- validate_controller_slot_refs(effect, targets, root) do
      validate_trigger_referents(effect, triggered_eff_refs(base_refs, targets), root)
    end
  end

  defp validate_delayed_spec(
         %{filter: filter, body: %{effect: effect} = body} = spec,
         :mana_spent,
         root,
         _int_vars
       ) do
    targets = Map.get(body, :targets, [])

    target_refs = %{
      allow_object?: true,
      allow_player?: false,
      allow_damage_amount?: false,
      allow_cast_spell?: false,
      allow_copy_spell?: true
    }

    with :ok <- validate_predicate(filter, root),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, root),
         true <-
           is_boolean(Map.get(spec, :once?, true)) ||
             {:error, {:invalid_delayed_trigger_once, Map.get(spec, :once?), root}},
         true <-
           Map.get(spec, :expires, :never) in [:end_of_turn, :never] ||
             {:error, {:invalid_expiry, spec}},
         :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, target_refs, root),
         :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, root),
         :ok <- validate_controller_slot_refs(effect, targets, root) do
      validate_trigger_referents(effect, triggered_eff_refs(target_refs, targets), root)
    end
  end

  defp validate_delayed_spec(other, _event_kind, root, _int_vars),
    do: {:error, {:invalid_delayed_trigger, other, root}}

  # --- CR 614 / CR 615 replacement patterns and modifications ---

  # Internal CR 614 / CR 615 replacement-pattern validator (exposed for direct
  # unit testing and manifest clause recording). `scope` is `:static` for a
  # permanent's replacement ability and `:floating` for a replacement effect
  # created by a resolving spell or ability. Only floating effects have locked
  # affected objects (`affected_object_ids`), so `:affected` is rejected in
  # `:static` scope where it could never match.
  @doc false
  def validate_replacement_pattern(
        {:damage, %{source_or_recipient: :self} = spec},
        root,
        _scope
      ) do
    validate_combat_flag(Map.get(spec, :combat, :any), root)
  end

  def validate_replacement_pattern({:damage, %{} = spec}, root, scope) do
    with :ok <- validate_pattern_pred(Map.get(spec, :source, :any), root, scope),
         :ok <- validate_pattern_pred(Map.get(spec, :recipient, :any), root, scope) do
      validate_combat_flag(Map.get(spec, :combat, :any), root)
    end
  end

  def validate_replacement_pattern({:gain_life, :you}, _root, _scope), do: :ok
  def validate_replacement_pattern({:create_tokens, :you}, _root, _scope), do: :ok

  def validate_replacement_pattern({:put_counters, pred}, root, _scope),
    do: validate_predicate(pred, root)

  def validate_replacement_pattern({:put_counters_by, actor, recipient, kind}, root, _scope) do
    with true <-
           actor in [:you, :opponent, :any] || {:error, {:invalid_counter_actor, actor, root}},
         :ok <-
           if(recipient == :permanent_or_player,
             do: :ok,
             else: validate_predicate(recipient, root)
           ),
         true <-
           (kind == :any or valid_permanent_counter_kind?(kind)) ||
             {:error, {:unsupported_counter_kind, kind, root}} do
      :ok
    end
  end

  def validate_replacement_pattern({:explore, pred}, root, _scope),
    do: validate_predicate(pred, root)

  def validate_replacement_pattern({:enters, pred}, root, _scope),
    do: validate_predicate(pred, root)

  def validate_replacement_pattern({:zone_move, %{object: obj, from: from, to: to}}, root, scope) do
    with :ok <- validate_pattern_pred(obj, root, scope),
         true <-
           from in [:any | @valid_source_zones] || {:error, {:invalid_from_zone, from, root}},
         true <-
           (to in @valid_source_zones and to != :battlefield) ||
             {:error, {:invalid_to_zone, to, root}} do
      :ok
    end
  end

  def validate_replacement_pattern(
        {:discard, %{object: :self, by: :opponent} = spec},
        root,
        :static
      ) do
    extra = Map.keys(spec) -- [:object, :by]

    if extra == [],
      do: :ok,
      else: {:error, {:unsupported_replacement_pattern, {:discard, spec}, root}}
  end

  def validate_replacement_pattern(other, root, _scope),
    do: {:error, {:unsupported_replacement_pattern, other, root}}

  # Internal CR 614 / CR 615 replacement-modification validator (exposed for
  # direct unit testing and manifest clause recording).
  @doc false
  def validate_replacement_modification({tag, n}, root)
      when tag in [:multiply_amount, :add_amount, :prevent_amount] do
    if is_integer(n) and n > 0, do: :ok, else: {:error, {:non_positive_literal, n, root}}
  end

  def validate_replacement_modification(:halve_floor, _root), do: :ok

  def validate_replacement_modification(:prevent, _root), do: :ok

  def validate_replacement_modification([_ | _] = parts, root) do
    validate_list(parts, fn
      :tapped -> :ok
      {:counters, kind, count} -> validate_entry_counters(kind, count, root)
      other -> {:error, {:unsupported_replacement_modification, other, root}}
    end)
  end

  def validate_replacement_modification({:redirect, :exile}, _root), do: :ok

  def validate_replacement_modification({:redirect, :battlefield, opts}, root)
      when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:controller]

    if extra == [] and Map.get(opts, :controller) == :owner do
      :ok
    else
      {:error, {:invalid_redirect_opts, opts, root}}
    end
  end

  def validate_replacement_modification({:redirect, :owner_library, opts}, root)
      when is_map(opts) and not is_struct(opts) do
    extra = Map.keys(opts) -- [:reveal?, :shuffle?]

    if extra == [] and is_boolean(Map.get(opts, :reveal?, false)) and
         is_boolean(Map.get(opts, :shuffle?, false)) do
      :ok
    else
      {:error, {:invalid_redirect_opts, opts, root}}
    end
  end

  def validate_replacement_modification(other, root),
    do: {:error, {:unsupported_replacement_modification, other, root}}

  defp validate_replacement_pair({:damage, _}, mod, _root)
       when mod == :prevent or elem(mod, 0) in [:multiply_amount, :prevent_amount],
       do: :ok

  defp validate_replacement_pair({:gain_life, :you}, {:add_amount, _}, _root), do: :ok
  defp validate_replacement_pair({:create_tokens, :you}, {:multiply_amount, _}, _root), do: :ok
  defp validate_replacement_pair({:put_counters, _}, {:multiply_amount, _}, _root), do: :ok

  defp validate_replacement_pair({:put_counters_by, _, _, _}, {:multiply_amount, _}, _root),
    do: :ok

  defp validate_replacement_pair({:put_counters_by, _, _, _}, :halve_floor, _root), do: :ok
  defp validate_replacement_pair({:explore, _}, {:multiply_amount, _}, _root), do: :ok
  defp validate_replacement_pair({:enters, _}, [_ | _], _root), do: :ok
  defp validate_replacement_pair({:zone_move, _}, {:redirect, :exile}, _root), do: :ok
  defp validate_replacement_pair({:zone_move, _}, {:redirect, :owner_library, _}, _root), do: :ok
  defp validate_replacement_pair({:discard, _}, {:redirect, :battlefield, _}, _root), do: :ok

  defp validate_replacement_pair(pattern, mod, root),
    do: {:error, {:incompatible_replacement_pair, pattern, mod, root}}

  defp validate_pattern_pred(:any, _root, _scope), do: :ok
  defp validate_pattern_pred(:affected, _root, :floating), do: :ok

  defp validate_pattern_pred(:affected, root, :static),
    do: {:error, {:affected_outside_floating_effect, root}}

  defp validate_pattern_pred(p, root, _scope), do: validate_predicate(p, root)

  defp validate_combat_flag(f, _root) when f in [:any, true, false], do: :ok
  defp validate_combat_flag(f, root), do: {:error, {:invalid_combat_flag, f, root}}

  defp validate_on_spend_effect(
         %{filter: filter, duration: dur, modifications: mods} = spec,
         eff,
         _slots
       )
       when not is_struct(spec) do
    extra = Map.keys(spec) -- [:filter, :duration, :modifications]

    with true <- extra == [] || {:error, {:unknown_on_spend_effect_keys, extra, eff}},
         :ok <- validate_predicate(filter, eff),
         :ok <- validate_trigger_referents(filter, @no_trigger_refs, eff),
         true <- dur in @durations || {:error, {:unsupported_duration, dur, eff}},
         true <-
           (proper_list?(mods) and not Enum.any?(mods, &player_scoped_mod?/1)) ||
             {:error, {:object_continuous_forbids_player_modifications, eff}},
         :ok <- validate_modifications(mods, eff, :literal_effect, MapSet.new()) do
      validate_trigger_referents(mods, @no_trigger_refs, eff)
    end
  end

  defp validate_on_spend_effect(other, eff, _slots),
    do: {:error, {:invalid_on_spend_effect, other, eff}}

  defp validate_custom_token_spec(spec, keywords, eff)
       when is_map(spec) and not is_struct(spec) and is_list(keywords) do
    extra =
      Map.keys(spec) --
        [:power, :toughness, :colors, :types, :subtypes, :supertypes, :name, :abilities]

    abilities = Map.get(spec, :abilities, [])

    with true <- extra == [] || {:error, {:unknown_token_spec_keys, extra, eff}},
         :ok <- validate_token_colors(Map.get(spec, :colors), eff),
         :ok <- validate_token_types(Map.get(spec, :types), eff),
         :ok <- validate_token_subtypes(Map.get(spec, :subtypes), eff),
         :ok <-
           validate_token_pt(
             Map.get(spec, :power),
             Map.get(spec, :toughness),
             Map.get(spec, :types),
             Map.get(spec, :subtypes),
             eff
           ),
         :ok <- validate_token_supertypes(Map.get(spec, :supertypes, []), eff),
         :ok <- validate_token_name(Map.get(spec, :name), eff),
         :ok <- validate_token_ability_and_keyword_lists(abilities, keywords, eff),
         :ok <- validate_list(keywords, &validate_keyword/1) do
      validate_list(abilities, &validate_ability/1)
    end
  end

  defp validate_custom_token_spec(spec, keywords, eff),
    do: {:error, {:invalid_custom_token_spec, {spec, keywords}, eff}}

  defp validate_pos_value_expr(n, eff, _slots, _vars) when is_integer(n) and n <= 0 do
    {:error, {:non_positive_literal, n, eff}}
  end

  defp validate_pos_value_expr({:if, cond_expr, a, b}, eff, slots, vars) do
    with :ok <- validate_cond_expr(cond_expr, eff, slots, vars),
         :ok <- validate_pos_value_expr(a, eff, slots, vars) do
      validate_pos_value_expr(b, eff, slots, vars)
    end
  end

  defp validate_pos_value_expr(expr, eff, slots, vars),
    do: validate_value_expr(expr, eff, slots, vars)

  defp validate_divided_or_pos_value_expr({:divided, {:slot, slot_id}, total}, root, slots, _vars)
       when is_atom(slot_id) do
    with :ok <- validate_slot_ref(slot_id, root, slots),
         true <-
           (total == :x or (is_integer(total) and total > 0)) ||
             {:error, {:invalid_divide_total, total, root}} do
      :ok
    end
  end

  defp validate_divided_or_pos_value_expr({:divided, slot_id}, root, slots, _vars)
       when is_atom(slot_id) do
    validate_slot_ref(slot_id, root, slots)
  end

  defp validate_divided_or_pos_value_expr(expr, root, slots, vars) do
    validate_pos_value_expr(expr, root, slots, vars)
  end

  defp valid_mana_entry?({mt, n}), do: mt in @mana_types and is_integer(n) and n > 0
  defp valid_mana_entry?(_), do: false

  defp validate_source_zones(zones) when is_list(zones) and zones != [] do
    if List.improper?(zones) or not Enum.all?(zones, &(&1 in @valid_source_zones)) do
      {:error, {:invalid_source_zones, zones}}
    else
      :ok
    end
  end

  defp validate_source_zones(other), do: {:error, {:invalid_source_zones, other}}

  defp validate_exclude_from_var(nil, _eff, _slots, _vars), do: :ok

  defp validate_exclude_from_var({:var, k, :controller}, eff, slots, vars) when is_atom(k),
    do: validate_exclude_from_var({:var, k}, eff, slots, vars)

  defp validate_exclude_from_var({:var, k}, eff, _slots, vars) when is_atom(k) do
    case Map.fetch(vars, k) do
      {:ok, :events} -> :ok
      {:ok, other_kind} -> {:error, {:wrong_let_var_kind, k, :events, other_kind, eff}}
      :error -> {:error, {:unbound_let_var, k, eff}}
    end
  end

  defp validate_exclude_from_var(other, eff, _slots, _vars),
    do: {:error, {:invalid_exclude_from_var, other, eff}}

  defp player_scoped_mod?({:player, _}), do: true
  defp player_scoped_mod?({:rule, :cant_lose}), do: true
  defp player_scoped_mod?({:rule, :cant_win}), do: true
  defp player_scoped_mod?({:rule, :cant_gain_life}), do: true
  defp player_scoped_mod?({:rule, {:set_max_hand_size, :infinity}}), do: true
  defp player_scoped_mod?({:rule, {:block_non_mana_activated_abilities, _}}), do: true
  defp player_scoped_mod?({:rule, {:cant_be_countered_filter, _}}), do: true
  defp player_scoped_mod?({:rule, {:conditional_flash, _}}), do: true
  defp player_scoped_mod?({:rule, {:extra_land_plays, _}}), do: true
  defp player_scoped_mod?({:rule, {:look_top_of_library, _}}), do: true
  defp player_scoped_mod?({:rule, {:spend_any_mana, _}}), do: true
  defp player_scoped_mod?({:rule, {:ignore_landwalk, _}}), do: true
  defp player_scoped_mod?({:rule, :cant_cycle}), do: true
  defp player_scoped_mod?({:rule, {:cycling_cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, {:ninjutsu_cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, {:buyback_cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, {:dash_cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, {:morph_cost_increase, _}}), do: true
  defp player_scoped_mod?({:rule, {:foretell_cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, :foretell_any_turn}), do: true
  defp player_scoped_mod?({:rule, {:cost_reduction, _}}), do: true
  defp player_scoped_mod?({:rule, {:cost_increase, _}}), do: true
  defp player_scoped_mod?({:rule, {:alt_cost_permission, _}}), do: true
  defp player_scoped_mod?({:rule, {:play_permission, _}}), do: true
  defp player_scoped_mod?(_), do: false

  defp validate_predicate_list(preds) do
    Enum.reduce_while(preds, :ok, fn pred, :ok ->
      case validate_predicate(pred) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_non_x_mana_cost(cost) when cost == %{}, do: :ok

  defp validate_non_x_mana_cost(cost) do
    allowed_atoms = [:generic | @mana_types]
    keys = Map.keys(cost)

    cond do
      not Enum.all?(keys, &valid_activated_mana_key?(&1, allowed_atoms)) ->
        {:error, {:unknown_mana_cost_keys, keys}}

      not Enum.all?(cost, fn {_k, v} -> is_integer(v) and v > 0 end) ->
        {:error, {:invalid_mana_cost_values, cost}}

      true ->
        :ok
    end
  end

  defp validate_activated_mana_cost(cost) when cost == %{}, do: :ok

  defp validate_activated_mana_cost(cost) do
    allowed_atoms = [:generic, :X | @mana_types]
    keys = Map.keys(cost)

    cond do
      not Enum.all?(keys, &valid_activated_mana_key?(&1, allowed_atoms)) ->
        {:error, {:unknown_mana_cost_keys, keys}}

      not Enum.all?(cost, fn {_k, v} -> is_integer(v) and v > 0 end) ->
        {:error, {:invalid_mana_cost_amounts, cost}}

      true ->
        :ok
    end
  end

  defp valid_activated_mana_key?(k, allowed_atoms) when is_atom(k), do: k in allowed_atoms

  defp valid_activated_mana_key?({:hybrid, a, b} = hk, _allowed_atoms) do
    Preme.ManaCost.canonicalize_key(hk) == {:ok, {:hybrid, a, b}}
  end

  defp valid_activated_mana_key?({:hybrid_2, c} = hk, _allowed_atoms) do
    Preme.ManaCost.canonicalize_key(hk) == {:ok, {:hybrid_2, c}}
  end

  defp valid_activated_mana_key?(_, _), do: false

  defp validate_normalized_mana_cost(cost) do
    allowed_keys = [:generic | @mana_types]
    keys = Map.keys(cost)

    cond do
      keys == [] ->
        {:error, {:empty_mana_cost, cost}}

      Enum.any?(keys, &(&1 == :X or match?({:hybrid, _, _}, &1))) ->
        {:error, {:unsupported_mana_cost_symbols, cost}}

      keys -- allowed_keys != [] ->
        {:error, {:unknown_mana_cost_keys, keys -- allowed_keys}}

      not Enum.all?(cost, fn {_k, v} -> is_integer(v) and v > 0 end) ->
        {:error, {:invalid_mana_cost_amounts, cost}}

      true ->
        :ok
    end
  end

  defp validate_additional_cost_choice(%{cost: cost}, ab) do
    with :ok <- validate_spell_cost_list(cost) do
      validate_trigger_referents(cost, @no_trigger_refs, ab)
    end
  end

  defp validate_additional_cost_choice(other, ab),
    do: {:error, {:invalid_additional_cost_choice, other, ab}}

  defp validate_grantor_in_cost(_cost, true, _ab), do: :ok

  defp validate_grantor_in_cost(cost, false, ab) do
    if proper_list?(cost) and Enum.any?(cost, &match?({:tap_object, :grantor}, &1)) do
      {:error, {:grantor_outside_granted_ability, ab}}
    else
      :ok
    end
  end

  @doc """
  Validates a reflexive triggered ability body in an isolated target and
  trigger-referent scope (CR 603.12).

  Checks `targets` via `validate_target_specs/1`, validates `effect` against
  only `targets`'s declared slots and empty lexical bindings, enforces
  `:divided` and player-only controller slot alignment, and forbids outer
  trigger or grantor referents.
  """
  @spec validate_reflexive_body(term(), term()) :: :ok | {:error, term()}
  def validate_reflexive_body(effect, targets) when is_list(targets) do
    with :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, @no_trigger_refs, effect),
         :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, effect),
         :ok <- validate_controller_slot_refs(effect, targets, effect) do
      validate_trigger_referents(effect, @no_trigger_refs, effect)
    end
  end

  def validate_reflexive_body(effect, targets),
    do: {:error, {:invalid_target_specs, targets, effect}}

  defp validate_divided_subject_match(subj, {:divided, slot_id}, eff) when is_atom(slot_id) do
    if subj == {:slot, slot_id} do
      :ok
    else
      {:error, {:divided_subject_mismatch, subj, slot_id, eff}}
    end
  end

  defp validate_divided_subject_match(subj, {:divided, {:slot, slot_id}, _total}, eff)
       when is_atom(slot_id) do
    if subj == {:slot, slot_id} do
      :ok
    else
      {:error, {:divided_subject_mismatch, subj, slot_id, eff}}
    end
  end

  defp validate_divided_subject_match(_subj, _amt, _eff), do: :ok

  defp validate_replacement_scope(
         :global,
         {:register_effect, :replacement,
          %{
            kind: :prevention,
            pattern: {:damage, %{source: :any, recipient: :any}},
            modification: :prevent
          }},
         _slots,
         _vars
       ),
       do: :ok

  defp validate_replacement_scope(subj, eff, slots, vars),
    do: validate_object_subject_expr(subj, eff, slots, vars)

  defp validate_prevention_party(%{to: subj}, eff, slots, vars) do
    validate_subject_expr(subj, eff, slots, vars)
  end

  defp validate_prevention_party(%{from: subj}, eff, slots, vars) do
    validate_object_subject_expr(subj, eff, slots, vars)
  end

  defp validate_prevention_amount(amt, %{to: subj}, eff, slots, vars) do
    with :ok <- validate_divided_or_pos_value_expr(amt, eff, slots, vars) do
      validate_divided_subject_match(subj, amt, eff)
    end
  end

  defp validate_prevention_amount(amt, %{from: _}, eff, slots, vars) do
    validate_pos_value_expr(amt, eff, slots, vars)
  end

  defp check_tracked_scope(vars, error) do
    if Map.has_key?(vars, @tracked_scope), do: :ok, else: {:error, error}
  end

  defp delayed_int_vars(vars, tracked_subj) do
    base = vars |> Enum.filter(fn {_k, v} -> v == :int end) |> Map.new()
    if is_nil(tracked_subj), do: base, else: Map.put(base, @tracked_scope, :objects)
  end

  defp validate_optional_tracked_subject(nil, _eff, _slots, _vars), do: :ok

  defp validate_optional_tracked_subject(subj, eff, slots, vars),
    do: validate_object_subject_expr(subj, eff, slots, vars)

  defp validate_delayed_step_opts(spec, eff) do
    step_filter = Map.get(spec, :filter, :any)
    min_turn_offset = Map.get(spec, :min_turn_offset)
    once? = Map.get(spec, :once?, true)
    expires = Map.get(spec, :expires, :never)

    cond do
      step_filter not in [nil, :any, :you, :controller, :opponent] ->
        {:error, {:invalid_delayed_step_filter, step_filter, eff}}

      not (is_nil(min_turn_offset) or (is_integer(min_turn_offset) and min_turn_offset > 0)) ->
        {:error, {:invalid_min_turn_offset, min_turn_offset, eff}}

      not is_boolean(once?) ->
        {:error, {:invalid_delayed_trigger_once, once?, eff}}

      expires not in [:end_of_turn, :never] ->
        {:error, {:invalid_expiry, spec}}

      true ->
        :ok
    end
  end

  defp validate_divided_refs(effect, targets, root) do
    divided_slots =
      targets
      |> Enum.filter(&(not is_nil(&1.divide)))
      |> MapSet.new(& &1.id)

    do_validate_divided_refs(effect, divided_slots, root)
  end

  defp do_validate_divided_refs({:divided, _, _} = unlowered, _divided_slots, root) do
    {:error, {:unlowered_divided_expr, unlowered, root}}
  end

  defp do_validate_divided_refs({:divided, slot_id}, divided_slots, root) do
    if MapSet.member?(divided_slots, slot_id) do
      :ok
    else
      {:error, {:divided_on_non_divided_slot, slot_id, root}}
    end
  end

  # Stop at nested ability boundaries (each validates its own divided target scope).
  defp do_validate_divided_refs({:create_delayed_trigger, _spec}, _divided_slots, _root), do: :ok
  defp do_validate_divided_refs({:layer6, {:grant_ability, _ab}}, _divided_slots, _root), do: :ok
  defp do_validate_divided_refs({:custom, _spec, _kws}, _divided_slots, _root), do: :ok

  defp do_validate_divided_refs({:copy_of, obj_subj, _exc}, divided_slots, root),
    do: do_validate_divided_refs(obj_subj, divided_slots, root)

  defp do_validate_divided_refs({:create_emblem, subj, _inner_ab}, divided_slots, root),
    do: do_validate_divided_refs(subj, divided_slots, root)

  defp do_validate_divided_refs({:add_mana_tracked, _m, mult, _spec}, divided_slots, root),
    do: do_validate_divided_refs(mult, divided_slots, root)

  defp do_validate_divided_refs(
         {:may_pay_cost, payer, cost, {:reflexive_trigger, _body}},
         divided_slots,
         root
       ) do
    with :ok <- do_validate_divided_refs(payer, divided_slots, root) do
      do_validate_divided_refs(cost, divided_slots, root)
    end
  end

  defp do_validate_divided_refs({:queue_reflexive_trigger, _body}, _divided_slots, _root), do: :ok

  defp do_validate_divided_refs(tuple, divided_slots, root) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> validate_list(&do_validate_divided_refs(&1, divided_slots, root))
  end

  defp do_validate_divided_refs(list, divided_slots, root) when is_list(list) do
    validate_list(list, &do_validate_divided_refs(&1, divided_slots, root))
  end

  defp do_validate_divided_refs(map, divided_slots, root)
       when is_map(map) and not is_struct(map) do
    map |> Map.values() |> validate_list(&do_validate_divided_refs(&1, divided_slots, root))
  end

  defp do_validate_divided_refs(_other, _divided_slots, _root), do: :ok

  # --- Mana restrictions, unless-choices, slot checks, and option validators ---

  defp validate_mana_restriction(%{} = spec, root) when not is_struct(spec) do
    extra = Map.keys(spec) -- [:spell, :ability_source]
    has_spell? = Map.has_key?(spec, :spell)
    has_ab? = Map.has_key?(spec, :ability_source)

    with true <- extra == [] || {:error, {:invalid_mana_restriction, spec, root}},
         true <- (has_spell? or has_ab?) || {:error, {:empty_mana_restriction, spec, root}},
         :ok <- if(has_spell?, do: validate_predicate(spec.spell, root), else: :ok) do
      if(has_ab?, do: validate_predicate(spec.ability_source, root), else: :ok)
    end
  end

  defp validate_mana_restriction({:forbid_spell, pred}, root), do: validate_predicate(pred, root)
  defp validate_mana_restriction(pred, root), do: validate_predicate(pred, root)

  defp validate_unless_alternative(
         %{option: opt, kind: kind, filter: pred, count: count} = alt,
         eff
       )
       when is_atom(opt) and kind in [:sacrifice, :discard] and is_integer(count) and count > 0 and
              not is_struct(alt) do
    extra = Map.keys(alt) -- [:option, :kind, :filter, :count]

    with true <- extra == [] || {:error, {:invalid_unless_alternative, alt, eff}} do
      validate_predicate(pred, eff)
    end
  end

  defp validate_unless_alternative(other, eff),
    do: {:error, {:invalid_unless_alternative, other, eff}}

  defp validate_pred_declared_slots({:controller, {:slot, id}}, slots, root) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  defp validate_pred_declared_slots({tag, {:slot, id}}, slots, root)
       when tag in [:same_object, :same_name_as] and is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  defp validate_pred_declared_slots({:attached_to_slot, id}, slots, root) when is_atom(id) do
    validate_slot_ref(id, root, slots)
  end

  defp validate_pred_declared_slots({comb, list}, slots, root)
       when comb in [:and, :or] and is_list(list) do
    validate_list(list, &validate_pred_declared_slots(&1, slots, root))
  end

  defp validate_pred_declared_slots({:not, inner}, slots, root),
    do: validate_pred_declared_slots(inner, slots, root)

  defp validate_pred_declared_slots(_other, _slots, _root), do: :ok

  defp validate_controller_slot_refs(effect, targets, root) do
    player_slots =
      targets
      |> Enum.filter(&target_spec_can_match_player?/1)
      |> MapSet.new(& &1.id)

    do_validate_controller_slot_refs(effect, player_slots, root)
  end

  defp do_validate_controller_slot_refs({:controller, {:slot, id}}, player_slots, root)
       when is_atom(id) do
    if MapSet.member?(player_slots, id) do
      :ok
    else
      {:error, {:controller_slot_requires_player_target, id, root}}
    end
  end

  defp do_validate_controller_slot_refs(
         {:layer2, {:set_controller, {:slot, id}}},
         player_slots,
         root
       )
       when is_atom(id) do
    if MapSet.member?(player_slots, id) do
      :ok
    else
      {:error, {:controller_slot_requires_player_target, id, root}}
    end
  end

  defp do_validate_controller_slot_refs({:create_delayed_trigger, _}, _ps, _root), do: :ok
  defp do_validate_controller_slot_refs({:layer6, {:grant_ability, _}}, _ps, _root), do: :ok
  defp do_validate_controller_slot_refs({:custom, _spec, _kws}, _ps, _root), do: :ok
  defp do_validate_controller_slot_refs({:queue_reflexive_trigger, _}, _ps, _root), do: :ok

  defp do_validate_controller_slot_refs({:copy_of, obj_subj, _exc}, ps, root),
    do: do_validate_controller_slot_refs(obj_subj, ps, root)

  defp do_validate_controller_slot_refs({:create_emblem, subj, _inner_ab}, ps, root),
    do: do_validate_controller_slot_refs(subj, ps, root)

  defp do_validate_controller_slot_refs({:add_mana_tracked, _m, mult, _spec}, ps, root),
    do: do_validate_controller_slot_refs(mult, ps, root)

  defp do_validate_controller_slot_refs(
         {:may_pay_cost, payer, cost, {:reflexive_trigger, _}},
         ps,
         root
       ) do
    with :ok <- do_validate_controller_slot_refs(payer, ps, root) do
      do_validate_controller_slot_refs(cost, ps, root)
    end
  end

  defp do_validate_controller_slot_refs(tuple, ps, root) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> validate_list(&do_validate_controller_slot_refs(&1, ps, root))
  end

  defp do_validate_controller_slot_refs(list, ps, root) when is_list(list) do
    validate_list(list, &do_validate_controller_slot_refs(&1, ps, root))
  end

  defp do_validate_controller_slot_refs(map, ps, root) when is_map(map) and not is_struct(map) do
    map |> Map.values() |> validate_list(&do_validate_controller_slot_refs(&1, ps, root))
  end

  defp do_validate_controller_slot_refs(_other, _ps, _root), do: :ok

  defp validate_triggered_shared_opts(ab, event) do
    with :ok <- validate_state_trigger_opt(ab, event),
         :ok <- validate_trigger_source_controller_opt(ab, event),
         :ok <- validate_trigger_caster_opt(ab, event),
         :ok <- validate_trigger_sacrificer_opt(ab, event),
         :ok <- validate_trigger_during_opt(ab),
         :ok <- validate_trigger_other_card_opt(ab, event),
         :ok <- validate_trigger_other_filter_opt(ab, event),
         :ok <- validate_trigger_echo_opt(ab) do
      validate_trigger_max_per_turn_opt(ab)
    end
  end

  defp validate_trigger_other_filter_opt(ab, event) do
    case Map.get(ab, :other_filter) do
      nil ->
        :ok

      pred ->
        if trigger_event_includes?(event, :blocks_creature) or
             trigger_event_includes?(event, :becomes_blocked_by) or
             Preme.IR.DamageTrigger.names_creature?(event) do
          validate_predicate(pred, ab)
        else
          {:error, {:invalid_other_filter, pred, event, ab}}
        end
    end
  end

  defp validate_trigger_echo_opt(ab) do
    with b when is_boolean(b) <- Map.get(ab, :echo?, false),
         c when is_boolean(c) <- Map.get(ab, :cumulative_upkeep?, false) do
      :ok
    else
      other -> {:error, {:invalid_echo_flag, other, ab}}
    end
  end

  defp validate_trigger_other_card_opt(ab, event) do
    case Map.get(ab, :other_card?, false) do
      false ->
        :ok

      true ->
        if trigger_event_includes?(event, :cycled) or
             trigger_event_includes?(event, :discards_card),
           do: :ok,
           else: {:error, {:invalid_other_card, true, event, ab}}

      other ->
        {:error, {:invalid_other_card, other, event, ab}}
    end
  end

  defp validate_state_trigger_opt(ab, :state_trigger) do
    if is_nil(Map.get(ab, :trigger_condition)) do
      {:error, {:invalid_state_trigger_condition, ab}}
    else
      :ok
    end
  end

  defp validate_state_trigger_opt(_ab, _event), do: :ok

  defp validate_trigger_source_controller_opt(ab, event) do
    case Map.get(ab, :source_controller) do
      nil ->
        :ok

      sc when sc in [:opponent, :you] ->
        if trigger_event_includes?(event, :becomes_targeted),
          do: :ok,
          else: {:error, {:invalid_source_controller, sc, ab}}

      sc ->
        {:error, {:invalid_source_controller, sc, ab}}
    end
  end

  defp validate_trigger_caster_opt(ab, event) do
    case Map.get(ab, :caster) do
      nil ->
        :ok

      caster when caster in [:you, :opponent, :any] ->
        if trigger_event_includes?(event, :cast_spell),
          do: :ok,
          else: {:error, {:invalid_caster, caster, ab}}

      caster ->
        {:error, {:invalid_caster, caster, ab}}
    end
  end

  defp validate_trigger_during_opt(ab) do
    during = Map.get(ab, :during)

    if during in [nil, :your_turn, :opponents_turn],
      do: :ok,
      else: {:error, {:invalid_during, during, ab}}
  end

  defp validate_trigger_max_per_turn_opt(ab) do
    case Map.get(ab, :max_triggers_per_turn) do
      nil -> :ok
      n when is_integer(n) and n > 0 -> :ok
      other -> {:error, {:invalid_max_triggers_per_turn, other, ab}}
    end
  end

  defp validate_triggered_mode_opts(ab, event) do
    unique_modes? = Map.get(ab, :unique_modes_per_object?, false)

    if is_boolean(unique_modes?) do
      validate_trigger_first_time_opt(ab, event)
    else
      {:error, {:invalid_unique_modes, unique_modes?, ab}}
    end
  end

  defp validate_triggered_effect_opts(ab, event) do
    with :ok <- validate_trigger_by_you_opt(ab, event),
         :ok <- validate_trigger_first_time_opt(ab, event) do
      validate_trigger_counter_kind_opt(ab, event)
    end
  end

  defp validate_trigger_by_you_opt(ab, event) do
    case Map.get(ab, :by_you?, false) do
      false ->
        :ok

      true ->
        if trigger_event_includes?(event, :counters_put),
          do: :ok,
          else: {:error, {:invalid_by_you, true, ab}}

      other ->
        {:error, {:invalid_by_you, other, ab}}
    end
  end

  defp validate_trigger_first_time_opt(ab, event) do
    case Map.get(ab, :first_time_each_turn?, false) do
      false ->
        :ok

      true when event in [:attacks, :life_gained, :cycled, :investigate] ->
        :ok

      other ->
        {:error, {:invalid_first_time_each_turn, other, event, ab}}
    end
  end

  defp validate_trigger_sacrificer_opt(ab, event) do
    case Map.get(ab, :sacrificer) do
      nil ->
        :ok

      who when who in [:controller, :opponent, :any] ->
        if trigger_event_includes?(event, :sacrificed) or
             trigger_event_includes?(event, :sacrificed_batch) do
          :ok
        else
          {:error, {:invalid_sacrificer_opt, who, event, ab}}
        end

      other ->
        {:error, {:invalid_sacrificer_opt, other, event, ab}}
    end
  end

  defp validate_trigger_counter_kind_opt(ab, event) do
    case Map.get(ab, :counter_kind) do
      nil ->
        :ok

      kind when is_binary(kind) ->
        cond do
          trigger_event_includes?(event, :counters_put) and valid_permanent_counter_kind?(kind) ->
            :ok

          trigger_event_includes?(event, :player_counters_added) and
              Characteristics.valid_player_counter_kind?(kind) ->
            :ok

          true ->
            {:error, {:unsupported_counter_kind, kind, ab}}
        end

      other ->
        {:error, {:unsupported_counter_kind, other, ab}}
    end
  end

  defp validate_play_permission_filter(:affected, :static, mod),
    do: {:error, {:affected_outside_floating_effect, mod}}

  defp validate_play_permission_filter(:affected, _scope, _mod), do: :ok
  defp validate_play_permission_filter(filter, _scope, mod), do: validate_predicate(filter, mod)

  defp validate_play_permission_flags(spec, mod) do
    if is_boolean(Map.get(spec, :allow_lands?, false)) and
         is_boolean(Map.get(spec, :as_adventure?, false)) and
         is_boolean(Map.get(spec, :per_permanent_type_per_turn?, false)) and
         is_boolean(Map.get(spec, :mana_of_any_type?, false)) do
      :ok
    else
      {:error, {:invalid_play_permission_mod, mod}}
    end
  end

  defp validate_cost_reduction_spec_value(mana, nil, _mod)
       when is_map(mana) and not is_struct(mana) do
    validate_normalized_mana_cost(mana)
  end

  defp validate_cost_reduction_spec_value(nil, amount, _mod)
       when is_integer(amount) and amount > 0 do
    :ok
  end

  defp validate_cost_reduction_spec_value(_mana, _amount, mod) do
    {:error, {:invalid_cost_reduction_mod, mod}}
  end

  defp validate_damage_batch_entry({subj, amt}, eff, slots, vars) do
    with :ok <- validate_subject_expr(subj, eff, slots, vars) do
      validate_pos_value_expr(amt, eff, slots, vars)
    end
  end

  defp validate_damage_batch_entry(other, eff, _slots, _vars) do
    {:error, {:invalid_deal_damage_batch_entry, other, eff}}
  end

  defp validate_search_library_opts(opts, eff, slots, vars) do
    allowed_keys = [:max, :up_to?, :destination, :tapped?, :reveal?, :shuffle?, :link_to_source?]
    extra = Map.keys(opts) -- allowed_keys
    dest = Map.get(opts, :destination)

    with true <- extra == [] || {:error, {:unknown_search_opts, extra, eff}},
         :ok <- validate_pos_value_expr(Map.get(opts, :max), eff, slots, vars),
         true <-
           dest in [:battlefield, :hand, :graveyard, :library_top, :exile] ||
             {:error, {:unsupported_search_destination, dest, eff}} do
      validate_search_library_flags(opts, dest, eff)
    end
  end

  defp validate_search_library_flags(opts, dest, eff) do
    flags = [
      Map.get(opts, :up_to?, false),
      Map.get(opts, :tapped?, false),
      Map.get(opts, :reveal?, false),
      Map.get(opts, :shuffle?, true),
      Map.get(opts, :link_to_source?, false)
    ]

    link? = Map.get(opts, :link_to_source?, false)

    cond do
      not Enum.all?(flags, &is_boolean/1) ->
        {:error, {:invalid_search_opt_flags, opts, eff}}

      link? and dest != :exile ->
        {:error, {:link_to_source_requires_exile, opts, eff}}

      true ->
        :ok
    end
  end

  defp validate_look_top_and_pick_opts(opts, eff, slots, vars) do
    allowed_keys = [
      :max,
      :up_to?,
      :destination,
      :rest_destination,
      :reveal?,
      :reveal_all?,
      :max_mv,
      :library_owner
    ]

    extra = Map.keys(opts) -- allowed_keys
    max = Map.get(opts, :max)
    dest = Map.get(opts, :destination)
    rest_dest = Map.get(opts, :rest_destination)
    lib_owner = Map.get(opts, :library_owner)

    with true <- extra == [] || {:error, {:unknown_look_opts, extra, eff}},
         :ok <- validate_look_max(max, eff),
         true <-
           dest in [:hand, :battlefield, :library_top] ||
             {:error, {:unsupported_look_destination, dest, eff}},
         true <-
           rest_dest in [:bottom_random, :graveyard, :top_any_order, :bottom_any_order] ||
             {:error, {:unsupported_look_rest_destination, rest_dest, eff}},
         :ok <-
           if(is_nil(lib_owner),
             do: :ok,
             else: validate_player_subject_expr(lib_owner, eff, slots, vars)
           ) do
      validate_look_reveal_and_mv(opts, eff, slots, vars)
    end
  end

  defp validate_look_max(:any_number, _eff), do: :ok
  defp validate_look_max(max, _eff) when is_integer(max) and max >= 0, do: :ok
  defp validate_look_max(max, eff), do: {:error, {:invalid_look_max, max, eff}}

  defp validate_look_reveal_and_mv(opts, eff, slots, vars) do
    reveal? = Map.get(opts, :reveal?, false)
    reveal_all? = Map.get(opts, :reveal_all?, false)
    up_to? = Map.get(opts, :up_to?, true)
    max_mv = Map.get(opts, :max_mv)

    with :ok <- validate_look_flags(reveal?, reveal_all?, up_to?, eff),
         :ok <- validate_look_mandatory_visibility(opts, up_to?, reveal_all?, max_mv, eff) do
      if is_nil(max_mv), do: :ok, else: validate_value_expr(max_mv, eff, slots, vars)
    end
  end

  defp validate_look_flags(reveal?, reveal_all?, up_to?, eff) do
    cond do
      not (is_boolean(reveal?) and is_boolean(reveal_all?)) ->
        {:error, {:invalid_look_reveal, reveal?, eff}}

      not is_boolean(up_to?) ->
        {:error, {:invalid_look_up_to, up_to?, eff}}

      true ->
        :ok
    end
  end

  defp validate_look_mandatory_visibility(opts, false, false, max_mv, eff) do
    if elem(eff, 3) not in [:any, :card] or not is_nil(max_mv) do
      {:error, {:invalid_mandatory_hidden_look_pick, opts, eff}}
    else
      :ok
    end
  end

  defp validate_look_mandatory_visibility(_opts, _up_to?, _reveal_all?, _max_mv, _eff), do: :ok

  defp validate_copy_exception_abilities(abilities, eff) when is_list(abilities) do
    validate_list(abilities, fn
      %{kind: kind} = ab when kind in @grantable_permanent_ability_kinds ->
        validate_ability(ab)

      ab ->
        {:error, {:ungrantable_copy_exception_ability, ab, eff}}
    end)
  end

  defp validate_copy_exception_abilities(abilities, eff) do
    {:error, {:invalid_copy_exception_abilities, abilities, eff}}
  end

  defp validate_choose_and_move_opts(opts, eff, slots, vars) do
    extra = Map.keys(opts) -- [:min, :max, :prompt_reason, :exclude_from_var, :tapped?]
    reason = Map.get(opts, :prompt_reason, :return)
    tapped? = Map.get(opts, :tapped?, false)

    with true <- extra == [] || {:error, {:unknown_choose_and_move_opts, extra, eff}},
         :ok <- validate_choose_and_move_bounds(opts, eff),
         true <- reason in [:return, :choose] || {:error, {:invalid_prompt_reason, reason, eff}},
         true <- is_boolean(tapped?) || {:error, {:invalid_choose_and_move_tapped, tapped?, eff}} do
      validate_exclude_from_var(Map.get(opts, :exclude_from_var), eff, slots, vars)
    end
  end

  defp validate_choose_and_move_bounds(opts, eff) do
    min_c = Map.get(opts, :min, 0)
    max_c = Map.get(opts, :max, 1)

    if valid_choose_bounds?(min_c, max_c),
      do: :ok,
      else: {:error, {:invalid_choose_and_move_bounds, opts, eff}}
  end

  defp valid_choose_bounds?(min_c, :any_number) when is_integer(min_c) and min_c >= 0, do: true

  defp valid_choose_bounds?(min_c, max_c)
       when is_integer(min_c) and min_c >= 0 and is_integer(max_c) and max_c >= min_c and
              max_c > 0,
       do: true

  defp valid_choose_bounds?(_, _), do: false

  defp validate_move_zone_opts(dest, opts, eff, vars) do
    extra = Map.keys(opts) -- [:from, :tapped?, :position, :counters, :controller, :effects]

    with true <- extra == [] || {:error, {:unsupported_move_zone_opts, opts, eff}},
         :ok <- validate_move_zone_from(Map.get(opts, :from), eff),
         :ok <- validate_move_zone_tapped(Map.get(opts, :tapped?, false), dest, eff),
         :ok <- validate_move_zone_position(Map.get(opts, :position), dest, eff),
         :ok <- validate_move_zone_counters(Map.get(opts, :counters, []), eff, vars),
         :ok <- validate_move_zone_controller(Map.get(opts, :controller), dest, eff) do
      validate_move_zone_effects(Map.get(opts, :effects, []), dest, eff)
    end
  end

  defp validate_move_zone_from(from, _eff)
       when from in [nil, :graveyard, :your_graveyard, :exile, :hand, :battlefield],
       do: :ok

  defp validate_move_zone_from(from, eff), do: {:error, {:invalid_move_zone_from, from, eff}}

  defp validate_move_zone_tapped(false, _dest, _eff), do: :ok
  defp validate_move_zone_tapped(true, :battlefield, _eff), do: :ok

  defp validate_move_zone_tapped(tapped?, _dest, eff),
    do: {:error, {:invalid_move_zone_tapped, tapped?, eff}}

  defp validate_move_zone_position(nil, _dest, _eff), do: :ok

  defp validate_move_zone_position(pos, :library, _eff)
       when pos in [:top, :bottom, :owner_choice],
       do: :ok

  defp validate_move_zone_position(pos, _dest, eff),
    do: {:error, {:invalid_move_zone_position, pos, eff}}

  defp validate_move_zone_counters(counters, eff, vars) when is_list(counters) do
    if not List.improper?(counters) and
         Enum.all?(counters, &valid_move_zone_counter?(&1, vars)) do
      :ok
    else
      {:error, {:invalid_enter_counters, counters, eff}}
    end
  end

  defp validate_move_zone_counters(counters, eff, _vars),
    do: {:error, {:invalid_enter_counters, counters, eff}}

  defp valid_move_zone_counter?({kind, n}, _vars) when is_integer(n) and n > 0,
    do: valid_permanent_counter_kind?(kind)

  defp valid_move_zone_counter?({kind, {:var_int, k}}, vars) when is_atom(k),
    do: valid_permanent_counter_kind?(kind) and Map.get(vars, k) == :int

  defp valid_move_zone_counter?(_, _vars), do: false

  defp validate_cumulative_upkeep_cost_list(costs, eff) do
    case validate_optional_cost_list(costs, :branch) do
      :ok -> :ok
      {:error, reason} -> {:error, {:invalid_cumulative_upkeep_costs, reason, eff}}
    end
  end

  defp valid_permanent_counter_kind?(kind) when is_binary(kind) do
    Characteristics.valid_permanent_counter_kind?(kind)
  end

  defp valid_permanent_counter_kind?(_), do: false

  defp validate_move_zone_controller(nil, _dest, _eff), do: :ok

  defp validate_move_zone_controller(ctrl, :battlefield, _eff)
       when ctrl in [:owner, :controller],
       do: :ok

  defp validate_move_zone_controller(ctrl, _dest, eff),
    do: {:error, {:invalid_move_zone_controller, ctrl, eff}}

  defp validate_move_zone_effects([], _dest, _eff), do: :ok

  defp validate_move_zone_effects(effects, :battlefield, eff) when is_list(effects) do
    cond do
      List.improper?(effects) ->
        {:error, {:invalid_move_zone_effects, effects, eff}}

      Enum.any?(effects, &player_scoped_mod?/1) ->
        {:error, {:object_continuous_forbids_player_modifications, eff}}

      Enum.any?(effects, &match?({:layer2, {:set_controller, :chosen_opponent}}, &1)) ->
        {:error, {:unsupported_entering_modification, :chosen_opponent, eff}}

      true ->
        validate_modifications(effects, eff, :effect, MapSet.new())
    end
  end

  defp validate_move_zone_effects(effects, _dest, eff),
    do: {:error, {:invalid_move_zone_effects, effects, eff}}

  defp proper_list?(list), do: is_list(list) and not List.improper?(list)

  defp validate_mode_spec(
         %ModeSpec{label: label, targets: targets, effect: effect} = ms,
         base_refs,
         _root
       )
       when is_binary(label) do
    target_refs = Map.put(base_refs, :allow_sacrificed_cost_object?, false)

    with :ok <- validate_target_specs(targets),
         :ok <- validate_trigger_referents(targets, target_refs, ms),
         :ok <- validate_effect(effect, slot_set(targets)),
         :ok <- validate_divided_refs(effect, targets, ms),
         :ok <- validate_controller_slot_refs(effect, targets, ms) do
      validate_trigger_referents(effect, triggered_eff_refs(base_refs, targets), ms)
    end
  end

  defp validate_mode_spec(other, _base_refs, root),
    do: {:error, {:invalid_mode_spec, other, root}}

  # CR 208.3: Creature and Vehicle tokens have non-negative integer P/T;
  # noncreature non-Vehicle tokens have no P/T (`nil, nil`).
  defp validate_token_pt(power, toughness, types, subtypes, eff) do
    if :creature in types or "Vehicle" in subtypes do
      validate_non_neg_pt_pair(power, toughness, eff)
    else
      validate_nil_pt_pair(power, toughness, eff)
    end
  end

  defp validate_non_neg_pt_pair(p, t, _eff)
       when is_integer(p) and is_integer(t) and p >= 0 and t >= 0,
       do: :ok

  defp validate_non_neg_pt_pair(p, t, eff), do: {:error, {:invalid_token_pt, {p, t}, eff}}

  defp validate_nil_pt_pair(nil, nil, _eff), do: :ok
  defp validate_nil_pt_pair(p, t, eff), do: {:error, {:invalid_token_pt, {p, t}, eff}}

  defp validate_token_colors(colors, eff) when is_list(colors) do
    if List.improper?(colors) or not Enum.all?(colors, &(&1 in @card_colors)) or
         length(Enum.uniq(colors)) != length(colors) do
      {:error, {:invalid_token_colors, colors, eff}}
    else
      :ok
    end
  end

  defp validate_token_colors(colors, eff), do: {:error, {:invalid_token_colors, colors, eff}}

  defp validate_token_types(types, eff) when is_list(types) and types != [] do
    if List.improper?(types) or not Enum.all?(types, &(&1 in @card_types)) or
         length(Enum.uniq(types)) != length(types) do
      {:error, {:invalid_token_types, types, eff}}
    else
      :ok
    end
  end

  defp validate_token_types(types, eff), do: {:error, {:invalid_token_types, types, eff}}

  defp validate_token_subtypes(subtypes, eff) when is_list(subtypes) and subtypes != [] do
    if List.improper?(subtypes) or
         not Enum.all?(subtypes, &(is_binary(&1) and byte_size(&1) > 0)) do
      {:error, {:invalid_token_subtypes, subtypes, eff}}
    else
      :ok
    end
  end

  defp validate_token_subtypes(subtypes, eff),
    do: {:error, {:invalid_token_subtypes, subtypes, eff}}

  defp validate_token_supertypes(supertypes, eff) when is_list(supertypes) do
    if List.improper?(supertypes) or not Enum.all?(supertypes, &(&1 in @supertypes)) or
         length(Enum.uniq(supertypes)) != length(supertypes) do
      {:error, {:invalid_token_supertypes, supertypes, eff}}
    else
      :ok
    end
  end

  defp validate_token_supertypes(supertypes, eff),
    do: {:error, {:invalid_token_supertypes, supertypes, eff}}

  defp validate_token_name(nil, _eff), do: :ok
  defp validate_token_name(name, _eff) when is_binary(name) and byte_size(name) > 0, do: :ok
  defp validate_token_name(name, eff), do: {:error, {:invalid_token_name, name, eff}}

  defp validate_token_ability_and_keyword_lists(abilities, keywords, eff) do
    cond do
      not is_list(abilities) or List.improper?(abilities) ->
        {:error, {:invalid_token_abilities, abilities, eff}}

      List.improper?(keywords) or length(Enum.uniq(keywords)) != length(keywords) ->
        {:error, {:invalid_token_keywords, keywords, eff}}

      true ->
        :ok
    end
  end

  defp validate_manifest_source(:hand, _eff, _slots, _vars), do: :ok

  defp validate_manifest_source({:library_top, count}, eff, slots, vars) do
    validate_pos_value_expr(count, eff, slots, vars)
  end

  defp validate_manifest_source(other, eff, _slots, _vars),
    do: {:error, {:invalid_manifest_source, other, eff}}

  defp validate_manifest_then_counters(nil, _eff, _slots, _vars), do: :ok

  defp validate_manifest_then_counters({kind, count}, eff, slots, vars) do
    with true <-
           valid_permanent_counter_kind?(kind) || {:error, {:unsupported_counter_kind, kind, eff}} do
      validate_pos_value_expr(count, eff, slots, vars)
    end
  end

  defp validate_manifest_then_counters(other, eff, _slots, _vars),
    do: {:error, {:invalid_manifest_then_counters, other, eff}}
end
