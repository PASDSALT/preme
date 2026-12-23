defmodule Preme.Characteristics do
  @moduledoc """
  Single read boundary for querying effective object characteristics and active
  game-rule continuous effects.

  Rules logic, combat calculations, targeting, state-based actions, and
  projections query effective values through this module rather than inspecting
  `obj.base` or `obj.controller_id` directly:

    * **Effective evaluation:** `get/2`, `get!/2`, `all/1`, `snapshot/1`,
      `rule_effects/1`, and `battlefield_for/2` delegate to `Preme.Layers`,
      which applies CR 613 continuous-effect layers (Layers 1–7), CR 613.10–613.11
      rule effects, and process-local snapshot caching.
    * **Characteristic and keyword queries:** `summoning_sick?/2`,
      `summoning_sick_for?/2`, `suspended?/2`, `has_keyword?/3`,
      `keyword_in_set?/2`, `landwalk_keywords/0`, `matches_landwalk?/2`,
      `total_toxic_value/1`, `has_protection_keyword?/1`, `protected_from?/4`,
      and `unattachable?/1`.
    * **Structural ability classification:** derives CR 113.6 functioning zones
      (`source_zones/2`, `functions_in_zone?/3`, plus CR 113.6e / 601.3d
      self-flash helpers), CR 606.2 loyalty-ability status (`loyalty_ability?/1`),
      and CR 605.1a activated mana-ability status (`mana_ability?/1`) directly
      from ability IR rather than stored boolean flags.
    * **Intrinsic and synthesized abilities:** builds CR 305.6 intrinsic
      basic-land mana abilities (`basic_land_mana_map/0` and internal layer
      helpers) and expands keyword abilities into per-instance triggered,
      replacement, and activated abilities for `Preme.Layers`.
    * **Counter-kind validation (CR 122.1):** parses general `±X/±Y` P/T
      counters for layer evaluation and validates supported permanent and player
      counter kinds (`valid_permanent_counter_kind?/1`,
      `valid_player_counter_kind?/1`, `valid_counter_kind_slot?/1`).
  """

  alias Preme.CardDefinition
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.IR.Op
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.Player
  alias Preme.Predicate.Match
  alias Preme.RuleEffects
  alias Preme.RulesText
  alias Preme.TargetSpec
  alias Preme.Zones

  @basic_land_mana %{
    "Plains" => :W,
    "Island" => :U,
    "Swamp" => :B,
    "Mountain" => :R,
    "Forest" => :G
  }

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

  @doc "CR 702.14: Returns the closed list of supported landwalk keyword atoms."
  @spec landwalk_keywords() :: [atom()]
  def landwalk_keywords, do: @landwalk_keywords

  @doc """
  CR 702.62b: Returns `true` iff the object is a face-up card in `:exile` with a
  `:suspend` ability and at least one `"time"` counter on it.

  Accepts either `(state, object_id)` or a pre-evaluated `(obj, chars)` pair.
  Returns `false` for unknown object IDs.
  """
  @spec suspended?(GameState.t() | GameObject.t(), GameObject.object_id() | t()) :: boolean()
  def suspended?(%GameState{} = state, object_id) when is_integer(object_id) do
    with {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, chars} <- get(state, object_id) do
      suspended?(obj, chars)
    else
      _ -> false
    end
  end

  def suspended?(
        %GameObject{zone: :exile, kind: :card, face_down?: false, counters: counters},
        %__MODULE__{abilities: abilities}
      ) do
    Map.get(counters || %{}, "time", 0) > 0 and
      Enum.any?(abilities, &match?(%{kind: :suspend}, &1))
  end

  def suspended?(_obj, _chars), do: false

  @doc """
  CR 702.14c: Returns `true` when `chars` has the `:land` card type and matches
  the quality required by landwalk keyword `kw` (basic land subtype, `:artifact`
  type, non-`:basic` or `:legendary` supertype, or `:snow` with `"Forest"` or
  `"Swamp"`).
  """
  @spec matches_landwalk?(t(), atom()) :: boolean()
  def matches_landwalk?(%__MODULE__{types: types} = chars, kw) do
    :land in types and landwalk_quality_matches?(chars, kw)
  end

  defp landwalk_quality_matches?(%{subtypes: sts}, :plainswalk), do: "Plains" in sts
  defp landwalk_quality_matches?(%{subtypes: sts}, :islandwalk), do: "Island" in sts
  defp landwalk_quality_matches?(%{subtypes: sts}, :swampwalk), do: "Swamp" in sts
  defp landwalk_quality_matches?(%{subtypes: sts}, :mountainwalk), do: "Mountain" in sts
  defp landwalk_quality_matches?(%{subtypes: sts}, :forestwalk), do: "Forest" in sts
  defp landwalk_quality_matches?(%{types: ts}, :artifact_landwalk), do: :artifact in ts
  defp landwalk_quality_matches?(%{supertypes: sus}, :nonbasic_landwalk), do: :basic not in sus
  defp landwalk_quality_matches?(%{supertypes: sus}, :legendary_landwalk), do: :legendary in sus

  defp landwalk_quality_matches?(%{supertypes: sus, subtypes: sts}, :snow_forestwalk),
    do: :snow in sus and "Forest" in sts

  defp landwalk_quality_matches?(%{supertypes: sus, subtypes: sts}, :snow_swampwalk),
    do: :snow in sus and "Swamp" in sts

  defp landwalk_quality_matches?(_chars, _kw), do: false

  @library_ops MapSet.new([
                 :draw,
                 :draw_card,
                 :draw_cards,
                 :mill,
                 :surveil,
                 :search_library,
                 :look_top_and_pick,
                 :look_top_and_pile_split,
                 :put_on_library,
                 :exile_top,
                 :exile_top_of_library,
                 :reveal_until_and_move,
                 :shuffle_zone_into_library,
                 :explore,
                 :manifest,
                 :manifest_dread,
                 :cloak
               ])

  @all_zone_kinds [:battlefield, :hand, :graveyard, :exile, :stack, :library, :command]

  @typedoc """
  An ability map carried by a card definition, object, or evaluated
  `t:Preme.Characteristics.t/0` (printed, granted, intrinsic basic-land, or
  synthesized from a keyword ability). `:id` and `:kind` are required; remaining
  fields depend on `:kind`.
  """
  @type ability :: %{
          required(:id) => term(),
          required(:kind) =>
            :activated
            | :triggered
            | :static
            | :static_group
            | :keyword
            | :replacement
            | :prevention
            | :spell
            | :enchant
            | :kicker
            | :flashback
            | :bestow
            | :additional_cost
            | :alternative_cost
            | :cast_restriction
            | :cast_permission
            | :cost_reduction
            | :conditional_flash_cost
            | :conditional_flash_sacrifice
            | :opening_hand
            | :deck_rule
            | :buyback
            | :dash
            | :morph
            | :disguise
            | :madness
            | :suspend
            | :foretell
            | :plot,
          optional(:line) => pos_integer(),
          optional(:source) => atom(),
          optional(:source_zones) => [atom()],
          optional(:targets) => [term()],
          optional(:cost) => term(),
          optional(:effect) => term(),
          optional(:keywords) => [atom()],
          optional(:event) => atom(),
          optional(:filter) => term(),
          optional(:condition) => term(),
          optional(:modifications) => [term()],
          optional(:applies_to) => atom(),
          optional(:replace_with) => atom(),
          optional(:text) => String.t(),
          optional(:equip?) => boolean(),
          optional(:cycling?) => boolean(),
          optional(:echo?) => boolean(),
          optional(:unearth?) => boolean(),
          optional(:cumulative_upkeep?) => boolean(),
          optional(:encore?) => boolean(),
          optional(:ninjutsu?) => boolean(),
          optional(:affinity?) => boolean(),
          optional(:station?) => boolean(),
          optional(:megamorph?) => boolean(),
          optional(:count) => pos_integer() | :x_nonzero,
          optional(:amount) => term(),
          optional(:mana) => ManaCost.normalized(),
          optional(:granted?) => boolean()
        }

  @typedoc """
  Effective characteristics of a `Preme.GameObject` after continuous effects
  (CR 613).

    * `name` — primary object name (`""` for nameless face-down objects).
    * `names` — `nil` for standard single-named objects, `[]` for nameless
      face-down objects, or the list of half names for split cards.
    * `mana_cost` / `mana_value` — effective mana cost (or `nil`) and derived
      integer mana value (CR 202.3).
    * `supertypes` / `types` / `subtypes` / `colors` — effective type line and
      color set.
    * `power` / `toughness` / `loyalty` / `defense` — effective numeric or
      unmodified stat values (`nil` when inapplicable to the object's types).
    * `keywords` — `MapSet` of effective keyword entries.
    * `abilities` — effective ability maps, including printed, granted,
      intrinsic basic-land, and synthesized keyword abilities.
    * `controller_id` — effective controller after Layer 2 control effects.
  """
  @type t :: %__MODULE__{
          name: String.t(),
          names: [String.t()] | nil,
          mana_cost: ManaCost.normalized() | nil,
          mana_value: non_neg_integer(),
          supertypes: [CardDefinition.supertype()],
          types: [CardDefinition.card_type()],
          subtypes: [String.t()],
          colors: [ManaCost.card_color()],
          power: CardDefinition.stat_value(),
          toughness: CardDefinition.stat_value(),
          loyalty: CardDefinition.stat_value(),
          defense: CardDefinition.stat_value(),
          keywords: MapSet.t(Op.keyword_entry()),
          abilities: [ability()],
          controller_id: Player.id()
        }

  defstruct [
    :name,
    :mana_cost,
    :power,
    :toughness,
    :loyalty,
    :defense,
    :controller_id,
    names: nil,
    mana_value: 0,
    supertypes: [],
    types: [],
    subtypes: [],
    colors: [],
    keywords: MapSet.new(),
    abilities: []
  ]

  defguardp is_copy_keyword(keyword)
            when keyword == :conspire or
                   (is_tuple(keyword) and tuple_size(keyword) == 2 and
                      elem(keyword, 0) == :casualty)

  @doc """
  CR 113.6: Derives the zone kind(s) in which `ability` functions structurally
  from its IR rather than per-card zone annotations (mirroring `mana_ability?/1`).

    * **Emblems (CR 113.6p):** explicit `source_zones: [:command]` takes
      precedence and returns `[:command]`.
    * **Pre-game / opening-hand:** `:opening_hand` functions in `[:hand]`
      (CR 103.6 / CR 113.6i); `:deck_rule` returns `[]`.
    * **Casting / alternative-cost / special-action abilities:**
      `:cast_permission`, `:bestow`, `:dash`, `:morph`, and `:disguise` function
      in all zones; `:flashback` in `[:graveyard]` (CR 702.34a); `:madness` in
      `[:hand]` (CR 702.35a); `:foretell`, `:plot`, and `:suspend` in
      `[:hand, :exile]`; `:spell`, `:kicker` (CR 702.33a), `:buyback`
      (CR 702.27a), `:cost_reduction`, `:additional_cost`, and `:alternative_cost`
      on `[:stack]` (CR 113.6d, CR 601.2b); `:cast_restriction`,
      `:conditional_flash_cost`, and `:conditional_flash_sacrifice` on `:stack`
      and castable zones `[:stack, :hand, :graveyard, :exile, :library]`
      (CR 113.6e).
    * **Keyword abilities:** `:changeling` and `:devoid` function in all zones
      (CR 113.6a / CR 604.3); `:conspire` and `{:casualty, _}` on `[:stack]`;
      `:jump_start` in `[:graveyard, :stack]`; `:retrace` and `{:dredge, _}` in
      `[:graveyard]`; `:aftermath` in all zones; `:fuse` in `[:hand, :stack]`;
      `{:squad, _}`, `{:offspring, _}`, `:cascade`, `:storm`, `:rebound`,
      `:convoke`, `:improvise`, `:delve`, and `:split_second` in
      `[:stack, :battlefield]`; other keywords on `[:battlefield]`.
    * **Static abilities:** P/T characteristic-defining abilities function in
      all zones (CR 113.6a / CR 604.3); `{:rule, :cant_be_countered}` and pure
      self-flash static abilities (`pure_self_flash_static?/1`) function on
      `[:stack]` (CR 113.6e); otherwise explicit `:source_zones` or
      `[:battlefield]`.
    * **Replacement effects (CR 113.6b / CR 614.1a):** self-to-graveyard-from-anywhere
      replacements function in all zones; self-discard replacements function in
      `[:hand]`.
    * **Activated abilities (CR 113.6j / CR 113.6m):** `unearth?: true` and
      `encore?: true` function in `[:graveyard]`; `ninjutsu?: true` functions in
      `[:hand]`; otherwise ordered cost elements and reachable effect ops are
      analyzed to detect moving `:self` out of `:graveyard` or `:hand` before any
      earlier cost or op places `:self` there.
    * **Triggered abilities (CR 113.6m):** self-`:cycled` triggers function in
      all zones (CR 702.29a); triggers whose own event puts `:self` into a
      graveyard (`:dies` on `:self`, or an Aura's `:dies` / `:leaves_battlefield`
      trigger referencing `:attached`) fall back to explicit `:source_zones` or
      `[:battlefield]`; otherwise effect ops are inspected for moving `:self` out
      of `:graveyard` or `:hand`.
    * **Default (CR 113.6):** explicit non-empty `:source_zones` if present,
      otherwise `[:battlefield]`.

  ## Options

    * `:subtypes` — the source object's subtypes (used to detect Aura triggers).
    * `:aura?` — boolean shortcut equivalent to `"Aura" in subtypes`.
  """
  @spec source_zones(map(), keyword()) :: [atom()]
  def source_zones(ability, opts \\ [])
  def source_zones(%{source_zones: [:command]}, _opts), do: [:command]
  def source_zones(%{kind: :opening_hand}, _opts), do: [:hand]
  def source_zones(%{kind: :deck_rule}, _opts), do: []
  def source_zones(%{kind: :cast_permission}, _opts), do: @all_zone_kinds
  def source_zones(%{kind: :flashback}, _opts), do: [:graveyard]
  def source_zones(%{kind: :madness}, _opts), do: [:hand]

  def source_zones(%{kind: kind}, _opts)
      when kind in [:bestow, :dash, :morph, :disguise],
      do: @all_zone_kinds

  def source_zones(%{kind: kind}, _opts)
      when kind in [:foretell, :plot, :suspend],
      do: [:hand, :exile]

  def source_zones(%{kind: kind}, _opts)
      when kind in [
             :spell,
             :kicker,
             :buyback,
             :cost_reduction,
             :additional_cost,
             :alternative_cost
           ],
      do: [:stack]

  def source_zones(%{kind: kind}, _opts)
      when kind in [:cast_restriction, :conditional_flash_cost, :conditional_flash_sacrifice],
      do: [:stack, :hand, :graveyard, :exile, :library]

  def source_zones(%{kind: :keyword, keywords: kws}, _opts) when is_list(kws) do
    cond do
      Enum.any?(kws, &(&1 in [:changeling, :devoid])) ->
        @all_zone_kinds

      Enum.any?(kws, &is_copy_keyword(&1)) ->
        [:stack]

      :jump_start in kws ->
        [:graveyard, :stack]

      Enum.any?(kws, &graveyard_keyword?/1) ->
        [:graveyard]

      :aftermath in kws ->
        @all_zone_kinds

      :fuse in kws ->
        [:hand, :stack]

      Enum.any?(
        kws,
        &stack_and_battlefield_keyword?/1
      ) ->
        [:stack, :battlefield]

      true ->
        [:battlefield]
    end
  end

  def source_zones(%{kind: :static, modifications: mods} = ab, _opts) when is_list(mods) do
    cond do
      Enum.any?(mods, fn
        {:layer7a, {:set_pt_cda, _}} -> true
        {:layer7a, {:set_pt_cda_pair, _, _}} -> true
        {:layer7a, {:set_cda_power, _}} -> true
        _ -> false
      end) ->
        @all_zone_kinds

      Enum.any?(mods, &match?({:rule, :cant_be_countered}, &1)) ->
        [:stack]

      pure_self_flash_static?(ab) ->
        [:stack]

      true ->
        Map.get(ab, :source_zones, [:battlefield])
    end
  end

  # CR 113.6b / CR 614.1a: "If this would be put into a graveyard from anywhere..."
  def source_zones(
        %{
          kind: :replacement,
          pattern: {:zone_move, %{object: :self, from: :any, to: :graveyard}}
        },
        _opts
      ) do
    @all_zone_kinds
  end

  # CR 113.6b / CR 614.1a: Self-discard replacement functions only from the hand.
  def source_zones(%{kind: :replacement, pattern: {:discard, %{object: :self}}}, _opts) do
    [:hand]
  end

  def source_zones(%{kind: :activated, unearth?: true}, _opts), do: [:graveyard]
  def source_zones(%{kind: :activated, encore?: true}, _opts), do: [:graveyard]
  def source_zones(%{kind: :activated, ninjutsu?: true}, _opts), do: [:hand]

  def source_zones(%{kind: :activated} = ab, _opts), do: activated_source_zones(ab)
  def source_zones(%{kind: :triggered} = ab, opts), do: triggered_source_zones(ab, opts)
  def source_zones(%{source_zones: zones}, _opts) when is_list(zones) and zones != [], do: zones
  def source_zones(_ab, _opts), do: [:battlefield]

  defp stack_and_battlefield_keyword?({kind, _}) when kind in [:squad, :offspring], do: true

  defp stack_and_battlefield_keyword?(kw),
    do: kw in [:cascade, :storm, :rebound, :convoke, :improvise, :delve, :split_second]

  defp graveyard_keyword?(:retrace), do: true
  defp graveyard_keyword?({:dredge, _}), do: true
  defp graveyard_keyword?(_), do: false

  @doc """
  CR 113.6e (second sentence): Returns `true` iff `ability` is an object's own
  static ability whose modifications exclusively grant itself `:flash` (so the
  entire ability functions only on `:stack`).
  """
  @spec pure_self_flash_static?(map()) :: boolean()
  def pure_self_flash_static?(%{kind: :static, filter: :self, modifications: [_ | _] = mods}) do
    Enum.all?(mods, &match?({:layer6, {:grant_keyword, :flash}}, &1))
  end

  def pure_self_flash_static?(_), do: false

  @doc """
  CR 113.6e / CR 601.3d: Returns `true` iff `ability` is an object's own
  static ability that includes granting itself `:flash`.
  """
  @spec self_flash_granting_static?(map()) :: boolean()
  def self_flash_granting_static?(%{kind: :static, filter: :self, modifications: mods})
      when is_list(mods) do
    Enum.any?(mods, &match?({:layer6, {:grant_keyword, :flash}}, &1))
  end

  def self_flash_granting_static?(_), do: false

  @doc """
  CR 601.3d: Returns `true` iff any ability in `abilities` (including members of
  a `:static_group`) is a self-flash-granting static ability whose condition is
  `nil` (unconditional) or evaluates to `true` for `player_id` casting `obj`.

  Reuses `snapshot.chars` when `snapshot` is supplied; otherwise evaluates all
  effective characteristics via `Preme.Layers.evaluate_all/1`.
  """
  @spec self_conditional_flash_met?(
          GameState.t(),
          term(),
          GameObject.t(),
          [map()],
          map() | nil
        ) :: boolean()
  def self_conditional_flash_met?(state, player_id, obj, abilities, snapshot \\ nil)
      when is_list(abilities) do
    case collect_self_flash_statics(abilities) do
      [] ->
        false

      flash_statics ->
        ctx = %{
          controller_id: player_id,
          source_object_id: obj.object_id,
          chars_map: snapshot_chars_map(state, snapshot)
        }

        Enum.any?(flash_statics, &static_condition_holds?(state, &1, ctx))
    end
  end

  defp snapshot_chars_map(_state, %{chars: cm}) when is_map(cm), do: cm
  defp snapshot_chars_map(state, _snapshot), do: Layers.evaluate_all(state)

  defp static_condition_holds?(_state, %{condition: nil}, _ctx), do: true

  defp static_condition_holds?(state, %{condition: cond_expr}, ctx),
    do: Eval.eval_bool(state, cond_expr, ctx, %{})

  defp static_condition_holds?(_state, _ab, _ctx), do: true

  defp collect_self_flash_statics(abilities) do
    Enum.flat_map(abilities, fn
      %{kind: :static_group, statics: subs} when is_list(subs) ->
        Enum.filter(subs, &self_flash_granting_static?/1)

      ab ->
        if self_flash_granting_static?(ab), do: [ab], else: []
    end)
  end

  defp activated_source_zones(ab) do
    cost = Map.get(ab, :cost, [])

    case cost_graveyard_disposition(cost) do
      :moves_self_out_of_graveyard -> [:graveyard]
      :puts_self_in_graveyard -> Map.get(ab, :source_zones, [:battlefield])
      :none -> activated_hand_or_effect_zones(ab, cost)
    end
  end

  defp activated_hand_or_effect_zones(ab, cost) do
    case cost_hand_disposition(cost) do
      :moves_self_out_of_hand -> [:hand]
      :puts_self_in_hand -> graveyard_or_default_zones(ab)
      :none -> effect_moved_source_zones(ab)
    end
  end

  defp graveyard_or_default_zones(ab) do
    if ability_effect_moves_self_from_graveyard?(ab),
      do: [:graveyard],
      else: Map.get(ab, :source_zones, [:battlefield])
  end

  defp effect_moved_source_zones(ab) do
    cond do
      ability_effect_moves_self_from_graveyard?(ab) -> [:graveyard]
      ability_effect_moves_self_from_hand?(ab) -> [:hand]
      true -> Map.get(ab, :source_zones, [:battlefield])
    end
  end

  defp triggered_source_zones(ab, opts) do
    event = Map.get(ab, :event)
    filter = Map.get(ab, :filter)
    aura? = aura_opt?(opts)

    cond do
      self_cycled_trigger?(event, filter) ->
        @all_zone_kinds

      trigger_puts_self_in_graveyard?(event, filter, aura?) ->
        Map.get(ab, :source_zones, [:battlefield])

      true ->
        effect_moved_source_zones(ab)
    end
  end

  defp aura_opt?(opts) do
    case Keyword.fetch(opts, :subtypes) do
      {:ok, subtypes} when is_list(subtypes) -> "Aura" in subtypes
      _ -> Keyword.get(opts, :aura?, false)
    end
  end

  defp self_cycled_trigger?(:cycled, :self), do: true
  defp self_cycled_trigger?({:any_of, evs}, :self) when is_list(evs), do: :cycled in evs
  defp self_cycled_trigger?(_, _), do: false

  @doc """
  CR 113.6: Returns `true` iff `ability` functions while its object is in
  `zone_kind`. Passes `opts` (`:subtypes` / `:aura?`) through to `source_zones/2`.
  """
  @spec functions_in_zone?(map(), atom(), keyword()) :: boolean()
  def functions_in_zone?(ability, zone_kind, opts \\ [])
      when is_map(ability) and is_atom(zone_kind) and is_list(opts) do
    zone_kind in source_zones(ability, opts)
  end

  # CR 113.6m: Inspect activated ability cost elements in order to tell whether
  # the cost moves :self out of the graveyard before any earlier cost puts it there.
  defp cost_graveyard_disposition(cost) when is_list(cost) do
    Enum.reduce_while(cost, :none, fn
      {:exile_from_graveyard, :self}, :none ->
        {:halt, :moves_self_out_of_graveyard}

      {:sacrifice, :self}, :none ->
        {:halt, :puts_self_in_graveyard}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp cost_graveyard_disposition(_), do: :none

  defp cost_hand_disposition(cost) when is_list(cost) do
    Enum.reduce_while(cost, :none, fn
      {:discard, :self}, :none ->
        {:halt, :moves_self_out_of_hand}

      {:return_to_hand, :self}, :none ->
        {:halt, :puts_self_in_hand}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp cost_hand_disposition(_), do: :none

  defp ability_effect_moves_self_from_hand?(%{modes: modes})
       when is_list(modes) and modes != [] do
    Enum.any?(modes, fn
      %{effect: eff} -> walk_hand_effect(eff, false) == :from_hand
      _ -> false
    end)
  end

  defp ability_effect_moves_self_from_hand?(ab) do
    walk_hand_effect(Map.get(ab, :effect), false) == :from_hand
  end

  # CR 113.6m: Walk the effect AST tracking whether an earlier op already moved
  # :self into :hand; sibling branches do not leak `put_in_hand?` across branches.
  defp walk_hand_effect(nil, put_in_hand?), do: {:ok, put_in_hand?}

  defp walk_hand_effect({:seq, ops}, put_in_hand?) when is_list(ops) do
    Enum.reduce_while(ops, {:ok, put_in_hand?}, fn op, {:ok, cur?} ->
      case walk_hand_effect(op, cur?) do
        :from_hand -> {:halt, :from_hand}
        {:ok, next?} -> {:cont, {:ok, next?}}
      end
    end)
  end

  defp walk_hand_effect({:let, _var, producer, body}, put_in_hand?) do
    case walk_hand_effect(producer, put_in_hand?) do
      :from_hand -> :from_hand
      {:ok, after_prod?} -> walk_hand_effect(body, after_prod?)
    end
  end

  defp walk_hand_effect({:let_objects, _var, _subj, body}, put_in_hand?),
    do: walk_hand_effect(body, put_in_hand?)

  defp walk_hand_effect({:let_int, _var, _expr, body}, put_in_hand?),
    do: walk_hand_effect(body, put_in_hand?)

  defp walk_hand_effect({:may, _subj, inner}, put_in_hand?) do
    case walk_hand_effect(inner, put_in_hand?) do
      :from_hand -> :from_hand
      {:ok, _} -> {:ok, put_in_hand?}
    end
  end

  defp walk_hand_effect({:if, _cond, then_op, else_op}, put_in_hand?) do
    with {:ok, then?} <- walk_hand_effect(then_op, put_in_hand?),
         {:ok, else?} <- walk_hand_effect(else_op, put_in_hand?) do
      {:ok, then? and else?}
    end
  end

  defp walk_hand_effect(
         {:may_pay_cost, _payer, costs, {:reflexive_trigger, %{effect: refl_eff}}},
         put_in_hand?
       ) do
    after_cost? = put_in_hand? or cost_hand_disposition(costs) == :puts_self_in_hand

    case walk_hand_effect(refl_eff, after_cost?) do
      :from_hand -> :from_hand
      {:ok, _} -> {:ok, put_in_hand?}
    end
  end

  defp walk_hand_effect({:may_pay_cost, _payer, costs, outcomes}, put_in_hand?)
       when is_map(outcomes) do
    after_cost? = put_in_hand? or cost_hand_disposition(costs) == :puts_self_in_hand

    with {:ok, paid?} <- walk_hand_effect(Map.get(outcomes, :if_paid), after_cost?),
         {:ok, not_paid?} <- walk_hand_effect(Map.get(outcomes, :if_not_paid), put_in_hand?) do
      {:ok, paid? and not_paid?}
    end
  end

  defp walk_hand_effect({:remove_counter_if_you_do, _subj, _kind, _n, body}, put_in_hand?) do
    case walk_hand_effect(body, put_in_hand?) do
      :from_hand -> :from_hand
      {:ok, _} -> {:ok, put_in_hand?}
    end
  end

  defp walk_hand_effect({:create_delayed_trigger, %{body: %{effect: delayed_eff}}}, put_in_hand?) do
    case walk_hand_effect(delayed_eff, put_in_hand?) do
      :from_hand -> :from_hand
      {:ok, _} -> {:ok, put_in_hand?}
    end
  end

  defp walk_hand_effect({:move_zone, :self, _dest, %{from: :hand}}, false), do: :from_hand
  defp walk_hand_effect({:move_zone, :self, _dest, %{from: :hand}}, true), do: {:ok, true}
  defp walk_hand_effect({:move_zone, :self, :hand, _}, _put_in_hand?), do: {:ok, true}
  defp walk_hand_effect(_op, put_in_hand?), do: {:ok, put_in_hand?}

  defp ability_effect_moves_self_from_graveyard?(%{modes: modes})
       when is_list(modes) and modes != [] do
    Enum.any?(modes, fn
      %{effect: eff} -> effect_moves_self_from_graveyard?(eff)
      _ -> false
    end)
  end

  defp ability_effect_moves_self_from_graveyard?(ab) do
    effect_moves_self_from_graveyard?(Map.get(ab, :effect))
  end

  # CR 113.6m: Walk the effect AST directly so sequential ops (`:seq`, `:let`)
  # propagate `put_in_gy?` forward while branching ops (`:if`, `:may_pay_cost`, `:may`)
  # analyze sibling branches independently without leaking `put_in_gy?` across branches.
  defp effect_moves_self_from_graveyard?(effect) do
    walk_gy_effect(effect, false) == :from_graveyard
  end

  defp walk_gy_effect(nil, put_in_gy?), do: {:ok, put_in_gy?}

  defp walk_gy_effect({:seq, ops}, put_in_gy?) when is_list(ops) do
    Enum.reduce_while(ops, {:ok, put_in_gy?}, fn op, {:ok, cur_gy?} ->
      case walk_gy_effect(op, cur_gy?) do
        :from_graveyard -> {:halt, :from_graveyard}
        {:ok, next_gy?} -> {:cont, {:ok, next_gy?}}
      end
    end)
  end

  defp walk_gy_effect({:let, _var, producer, body}, put_in_gy?) do
    case walk_gy_effect(producer, put_in_gy?) do
      :from_graveyard -> :from_graveyard
      {:ok, after_prod?} -> walk_gy_effect(body, after_prod?)
    end
  end

  defp walk_gy_effect({:let_objects, _var, _subj, body}, put_in_gy?) do
    walk_gy_effect(body, put_in_gy?)
  end

  defp walk_gy_effect({:let_int, _var, _expr, body}, put_in_gy?) do
    walk_gy_effect(body, put_in_gy?)
  end

  defp walk_gy_effect({:may, _subj, inner}, put_in_gy?) do
    case walk_gy_effect(inner, put_in_gy?) do
      :from_graveyard -> :from_graveyard
      {:ok, _} -> {:ok, put_in_gy?}
    end
  end

  defp walk_gy_effect({:if, _cond, then_op, else_op}, put_in_gy?) do
    with {:ok, then_gy?} <- walk_gy_effect(then_op, put_in_gy?),
         {:ok, else_gy?} <- walk_gy_effect(else_op, put_in_gy?) do
      {:ok, then_gy? and else_gy?}
    end
  end

  defp walk_gy_effect(
         {:may_pay_cost, _payer, costs, {:reflexive_trigger, %{effect: refl_eff}}},
         put_in_gy?
       ) do
    case apply_cost_gy_disposition(costs, put_in_gy?) do
      :from_graveyard ->
        :from_graveyard

      {:ok, after_cost_gy?} ->
        walk_optional_gy_branch(refl_eff, after_cost_gy?, put_in_gy?)
    end
  end

  defp walk_gy_effect({:may_pay_cost, _payer, costs, outcomes}, put_in_gy?)
       when is_map(outcomes) do
    paid_op = Map.get(outcomes, :if_paid)
    not_paid_op = Map.get(outcomes, :if_not_paid)

    with {:ok, after_cost_gy?} <- apply_cost_gy_disposition(costs, put_in_gy?),
         {:ok, paid_gy?} <- walk_gy_effect(paid_op, after_cost_gy?),
         {:ok, not_paid_gy?} <- walk_gy_effect(not_paid_op, put_in_gy?) do
      {:ok, paid_gy? and not_paid_gy?}
    end
  end

  defp walk_gy_effect({:remove_counter_if_you_do, _subj, _kind, _n, body}, put_in_gy?) do
    case walk_gy_effect(body, put_in_gy?) do
      :from_graveyard -> :from_graveyard
      {:ok, _} -> {:ok, put_in_gy?}
    end
  end

  defp walk_gy_effect({:create_delayed_trigger, %{body: %{effect: delayed_eff}}}, put_in_gy?) do
    case walk_gy_effect(delayed_eff, put_in_gy?) do
      :from_graveyard -> :from_graveyard
      {:ok, _} -> {:ok, put_in_gy?}
    end
  end

  defp walk_gy_effect({:move_zone, :self, _dest, %{from: :graveyard}}, false), do: :from_graveyard
  defp walk_gy_effect({:move_zone, :self, _dest, %{from: :graveyard}}, true), do: {:ok, true}

  defp walk_gy_effect(op, put_in_gy?) do
    if op_puts_self_in_graveyard?(op), do: {:ok, true}, else: {:ok, put_in_gy?}
  end

  defp apply_cost_gy_disposition(costs, put_in_gy?) do
    case cost_graveyard_disposition(costs) do
      :moves_self_out_of_graveyard when not put_in_gy? -> :from_graveyard
      :moves_self_out_of_graveyard -> {:ok, true}
      :puts_self_in_graveyard -> {:ok, true}
      :none -> {:ok, put_in_gy?}
    end
  end

  defp walk_optional_gy_branch(eff, branch_gy?, fallback_gy?) do
    case walk_gy_effect(eff, branch_gy?) do
      :from_graveyard -> :from_graveyard
      {:ok, _} -> {:ok, fallback_gy?}
    end
  end

  defp op_puts_self_in_graveyard?({:sacrifice, :self}), do: true
  defp op_puts_self_in_graveyard?({:destroy, :self}), do: true
  defp op_puts_self_in_graveyard?({:move_zone, :self, :graveyard, _}), do: true
  defp op_puts_self_in_graveyard?(_), do: false

  # CR 113.6m: Only a trigger condition that specifies :self is put into the graveyard
  # (or, if the object is an Aura, that the enchanted permanent leaves the battlefield)
  # exempts a return-from-graveyard effect from functioning solely in the graveyard.
  defp trigger_puts_self_in_graveyard?(:dies, filter, aura?),
    do: filter == :self or (aura? and filter_references_attached?(filter))

  defp trigger_puts_self_in_graveyard?(:leaves_battlefield, filter, aura?),
    do: aura? and filter_references_attached?(filter)

  defp trigger_puts_self_in_graveyard?({:any_of, evs}, filter, aura?) when is_list(evs),
    do: Enum.any?(evs, &trigger_puts_self_in_graveyard?(&1, filter, aura?))

  defp trigger_puts_self_in_graveyard?(_, _filter, _aura?), do: false

  defp filter_references_attached?({:predicate, pred}), do: pred_requires_attached?(pred)
  defp filter_references_attached?(_), do: false

  defp pred_requires_attached?(:attached), do: true

  defp pred_requires_attached?({:and, preds}) when is_list(preds),
    do: Enum.any?(preds, &pred_requires_attached?/1)

  defp pred_requires_attached?({:or, preds}) when is_list(preds) and preds != [],
    do: Enum.all?(preds, &pred_requires_attached?/1)

  defp pred_requires_attached?(_), do: false

  @doc """
  CR 606.2: Derives loyalty-ability status structurally from the presence of a
  `{:loyalty, _}` cost element on an `:activated` ability rather than from a
  stored boolean flag.
  """
  @spec loyalty_ability?(ability()) :: boolean()
  def loyalty_ability?(%{kind: :activated} = ability) do
    loyalty_cost?(Map.get(ability, :cost, []))
  end

  def loyalty_ability?(_), do: false

  @doc """
  CR 605.1a (2026-11-06): Derives activated mana-ability status structurally
  from `kind`, `targets`, `cost`, and `effect` rather than from a stored boolean
  flag, ignoring non-self replacement effects.

  Returns `true` iff `ability` is `:activated` and:
    1. does not require a target (`targets` is empty);
    2. is not a loyalty ability (no `{:loyalty, _}` cost);
    3. has a reachable op that could add mana to a player's mana pool;
    4. neither its cost nor its effect moves any card to or from a library
       (nested abilities such as delayed/reflexive triggers, granted abilities,
       emblems, custom token specs, and copy exceptions are separate abilities
       per CR 603.7, CR 603.12, and CR 114 and are excluded via
       `Preme.IR.EffectScope`).
  """
  @spec mana_ability?(ability()) :: boolean()
  def mana_ability?(%{kind: :activated} = ability) do
    targets = Map.get(ability, :targets, [])
    cost = Map.get(ability, :cost, [])
    effect = Map.get(ability, :effect)

    targets == [] and
      not loyalty_cost?(cost) and
      effect_could_add_mana?(effect) and
      not cost_moves_library_card?(cost) and
      not moves_library_card?(effect)
  end

  def mana_ability?(_), do: false

  @doc """
  CR 301.5c, 303.4d, 310.10: an Aura or Equipment that is also a creature can't be attached
  to anything, and neither can a battle.
  """
  @spec unattachable?([atom()]) :: boolean()
  def unattachable?(types), do: :creature in types or :battle in types

  @doc """
  CR 305.6: Returns the mapping from the five basic land subtypes (`"Plains"`,
  `"Island"`, `"Swamp"`, `"Mountain"`, `"Forest"`) to their intrinsic mana color
  atoms.
  """
  @spec basic_land_mana_map() :: %{required(String.t()) => ManaCost.mana_type()}
  def basic_land_mana_map, do: @basic_land_mana

  @doc """
  Returns `{:ok, chars}` with the effective characteristics of `object_id` in
  `state` (evaluated through `Preme.Layers.evaluate_object/2`), or
  `{:error, {:unknown_object, object_id}}` if `object_id` is not present.
  """
  @spec get(GameState.t(), GameObject.object_id()) ::
          {:ok, t()} | {:error, {:unknown_object, GameObject.object_id()}}
  def get(%GameState{} = state, object_id) do
    with {:ok, _obj} <- GameState.fetch_object(state, object_id) do
      {:ok, Layers.evaluate_object(state, object_id)}
    end
  end

  @doc """
  Bang variant of `get/2`; returns effective characteristics for `object_id`
  and raises `MatchError` if `object_id` is unknown.
  """
  @spec get!(GameState.t(), GameObject.object_id()) :: t()
  def get!(%GameState{} = state, object_id) do
    {:ok, chars} = get(state, object_id)
    chars
  end

  @doc """
  Evaluates effective characteristics for every live object in `state` via
  `Preme.Layers.evaluate_all/1`, returning `%{object_id => chars}`.
  """
  @spec all(GameState.t()) :: %{optional(GameObject.object_id()) => t()}
  def all(%GameState{} = state) do
    Layers.evaluate_all(state)
  end

  @doc """
  Evaluates all effective object characteristics and CR 613.10–613.11 rule
  effects in a single pass via `Preme.Layers.evaluate_snapshot/1` (using the
  process-local snapshot cache).
  """
  @spec snapshot(GameState.t()) :: Layers.snapshot()
  def snapshot(%GameState{} = state) do
    Layers.evaluate_snapshot(state)
  end

  @doc """
  Evaluates active CR 613.10–613.11 game-rule continuous effects
  (`Preme.RuleEffects.t()`) via `Preme.Layers.rule_effects/1`.
  """
  @spec rule_effects(GameState.t()) :: RuleEffects.t()
  def rule_effects(%GameState{} = state) do
    Layers.rule_effects(state)
  end

  @doc """
  Returns all battlefield `%Preme.GameObject{}` structs controlled by
  `player_id` according to effective `controller_id` (CR 613.1b Layer 2), in
  battlefield zone order.
  """
  @spec battlefield_for(GameState.t(), Player.id()) :: [GameObject.t()]
  def battlefield_for(%GameState{} = state, player_id) do
    case Zones.objects(state, :battlefield) do
      [] ->
        []

      bf_objs ->
        chars_map = all(state)
        Enum.filter(bf_objs, &(Map.fetch!(chars_map, &1.object_id).controller_id == player_id))
    end
  end

  @doc """
  CR 302.6 / CR 602.5a: Returns `true` if `object_id` is a creature on
  `:battlefield` without haste that has not been continuously controlled by its
  effective controller since their most recent turn began. Returns `false` for
  unknown object IDs.
  """
  @spec summoning_sick?(GameState.t(), GameObject.object_id()) :: boolean()
  def summoning_sick?(%GameState{} = state, object_id) do
    with {:ok, obj} <- GameState.fetch_object(state, object_id),
         {:ok, chars} <- get(state, object_id) do
      summoning_sick_for?(obj, chars)
    else
      _ -> false
    end
  end

  @doc """
  CR 302.6 / CR 602.5a: Pre-evaluated variant of `summoning_sick?/2` operating
  directly on `(obj, chars)`.
  """
  @spec summoning_sick_for?(GameObject.t(), t()) :: boolean()
  def summoning_sick_for?(%GameObject{zone: :battlefield} = obj, %__MODULE__{} = chars) do
    :creature in chars.types and
      not MapSet.member?(chars.keywords, :haste) and
      obj.controlled_since_turn_start != chars.controller_id
  end

  def summoning_sick_for?(_obj, _chars), do: false

  @doc """
  Returns `true` if `object_id` has effective `keyword` (via `keyword_in_set?/2`),
  or `false` if `object_id` is unknown.
  """
  @spec has_keyword?(GameState.t(), GameObject.object_id(), atom()) :: boolean()
  def has_keyword?(%GameState{} = state, object_id, keyword) do
    case get(state, object_id) do
      {:ok, %__MODULE__{keywords: kw}} -> keyword_in_set?(kw, keyword)
      {:error, _} -> false
    end
  end

  @doc """
  Checks keyword membership in `kw_set`, matching both bare and parameterized
  variants for the following keyword families:

    * `:hexproof` — `:hexproof`, `{:hexproof_from, _}` (CR 702.11e)
    * `:ward` — `:ward`, `{:ward, _}` (CR 702.21a)
    * `:crew` — `:crew`, `{:crew, _}` (CR 702.122a)
    * `:bushido` — `:bushido`, `{:bushido, _}` (CR 702.45a)
    * `:soulshift` — `:soulshift`, `{:soulshift, _}` (CR 702.46a)
    * `:protection` — `:protection`, `{:protection, _}`, `{:protection, _, _}` (CR 702.16)
    * `:bloodthirst` — `:bloodthirst`, `:bloodthirst_x`, `{:bloodthirst, _}` (CR 702.54a–b)
    * `:toxic` — `:toxic`, `{:toxic, _}` (CR 702.164a)
    * `:backup` — `:backup`, `{:backup, _}` (CR 702.165a)
    * `:cycling` — `:cycling`, `{:typecycling, _}` (CR 702.29f)

  All other keywords fall back to exact `MapSet.member?/2` lookup.
  """
  @spec keyword_in_set?(MapSet.t(term()), atom()) :: boolean()
  def keyword_in_set?(kw_set, :hexproof) do
    Enum.any?(kw_set, fn
      :hexproof -> true
      {:hexproof_from, _} -> true
      _ -> false
    end)
  end

  def keyword_in_set?(kw_set, :ward) do
    Enum.any?(kw_set, fn
      :ward -> true
      {:ward, _} -> true
      _ -> false
    end)
  end

  # CR 702.122a: Crew N is a crew keyword ability.
  def keyword_in_set?(kw_set, :crew) do
    Enum.any?(kw_set, fn
      :crew -> true
      {:crew, _} -> true
      _ -> false
    end)
  end

  # CR 702.45a: Bushido N is a bushido keyword ability.
  def keyword_in_set?(kw_set, :bushido) do
    Enum.any?(kw_set, fn
      :bushido -> true
      {:bushido, _} -> true
      _ -> false
    end)
  end

  # CR 702.46a: Soulshift N is a soulshift keyword ability.
  def keyword_in_set?(kw_set, :soulshift) do
    Enum.any?(kw_set, fn
      :soulshift -> true
      {:soulshift, _} -> true
      _ -> false
    end)
  end

  # CR 702.16: "Protection from [quality]" is a variant of the protection ability.
  def keyword_in_set?(kw_set, :protection) do
    Enum.any?(kw_set, fn
      :protection -> true
      {:protection, _} -> true
      {:protection, _, _} -> true
      _ -> false
    end)
  end

  # CR 702.54a–b: Bloodthirst N and Bloodthirst X are bloodthirst keyword abilities.
  def keyword_in_set?(kw_set, :bloodthirst) do
    Enum.any?(kw_set, fn
      :bloodthirst -> true
      :bloodthirst_x -> true
      {:bloodthirst, _} -> true
      _ -> false
    end)
  end

  # CR 702.164a: Toxic N is a toxic keyword ability.
  def keyword_in_set?(kw_set, :toxic) do
    Enum.any?(kw_set, fn
      :toxic -> true
      {:toxic, _} -> true
      _ -> false
    end)
  end

  # CR 702.165a: Backup N is a backup keyword ability.
  def keyword_in_set?(kw_set, :backup) do
    Enum.any?(kw_set, fn
      :backup -> true
      {:backup, _} -> true
      _ -> false
    end)
  end

  # CR 702.29f: Typecycling is a variant of cycling.
  def keyword_in_set?(kw_set, :cycling) do
    Enum.any?(kw_set, fn
      :cycling -> true
      {:typecycling, _} -> true
      _ -> false
    end)
  end

  def keyword_in_set?(kw_set, keyword), do: MapSet.member?(kw_set, keyword)

  @doc """
  CR 702.164b: Returns the total toxic value of `chars` by summing `n` across all
  `{:toxic, n}` entries in `chars.abilities` (preserving multiplicity of identical
  toxic N instances and honoring Layer 6 ability removal).
  """
  @spec total_toxic_value(t() | nil) :: non_neg_integer()
  def total_toxic_value(%__MODULE__{abilities: abilities}) when is_list(abilities) do
    Enum.reduce(abilities, 0, fn
      %{kind: :keyword, keywords: kws}, acc when is_list(kws) ->
        Enum.reduce(kws, acc, fn
          {:toxic, n}, sum when is_integer(n) and n > 0 -> sum + n
          _, sum -> sum
        end)

      _, acc ->
        acc
    end)
  end

  def total_toxic_value(_), do: 0

  @doc """
  CR 702.16: Returns `true` if `keywords` contains any parameterized protection
  entry (`{:protection, _}` or `{:protection, _, _}`). Used as a fast-path guard
  before evaluating `protected_from?/4`.
  """
  @spec has_protection_keyword?(MapSet.t(term()) | [term()]) :: boolean()
  def has_protection_keyword?(keywords) do
    Enum.any?(keywords, fn
      {:protection, _} -> true
      {:protection, _, _} -> true
      _ -> false
    end)
  end

  @doc """
  CR 702.16a–j / CR 702.16n: Returns `true` when any protection keyword in
  `keywords` protects against the source described by `source_chars` and
  `source_ctx`.

  `{:protection, :everything}` matches unconditionally (even if `source_chars`
  is `nil`). An exempt Aura (`{:protection, pred, {:exempt, aura_oid}}`) is
  excluded only for attachment checks where `exempt_attachment_oid == aura_oid`;
  for targeting, damage, blocking, and non-Aura attachments, callers pass `nil`
  so CR 702.16b/e/f still apply.
  """
  @spec protected_from?(
          MapSet.t(term()) | [term()],
          map() | nil,
          map(),
          GameObject.object_id() | nil
        ) :: boolean()
  def protected_from?(keywords, source_chars, source_ctx, exempt_attachment_oid \\ nil) do
    Enum.any?(keywords, fn
      {:protection, :everything} ->
        true

      {:protection, pred} when is_map(source_chars) ->
        Match.matches_object?(source_chars, Match.normalize(pred), source_ctx)

      {:protection, pred, {:exempt, exempt_oid}} when is_map(source_chars) ->
        (is_nil(exempt_attachment_oid) or exempt_attachment_oid != exempt_oid) and
          Match.matches_object?(source_chars, Match.normalize(pred), source_ctx)

      _ ->
        false
    end)
  end

  @doc false
  # Synthesizes explicit per-instance `:triggered`, `:replacement`, and
  # `:activated` abilities from printed `:keyword` and `:suspend` entries (called
  # by `Preme.Layers.Base`, `Preme.Layers.CardMeta`, and
  # `Preme.Templates.RuntimeSemantics`) so multiple instances trigger or apply
  # independently and preserve card-text `line` metadata.
  @spec synthesize_keyword_triggers([ability()]) :: [ability()]
  def synthesize_keyword_triggers(abilities) when is_list(abilities) do
    Enum.flat_map(abilities, fn
      %{kind: :keyword, keywords: kws} = ab when is_list(kws) ->
        line = Map.get(ab, :line, 1)
        ab_id = Map.get(ab, :id, {:line, line})

        kws
        |> Enum.with_index()
        |> Enum.flat_map(fn {kw, kw_idx} ->
          synthesize_single_keyword_trigger(kw, {:keyword_trigger, ab_id, kw_idx}, line, nil)
        end)

      %{kind: :suspend} = ab ->
        line = Map.get(ab, :line, 1)
        ab_id = Map.get(ab, :id, {:line, line})
        synthesize_suspend_triggers(ab_id, line, nil)

      _ ->
        []
    end)
  end

  def synthesize_keyword_triggers(_), do: []

  @doc false
  # CR 702.62a: Synthesizes the two `:exile` triggered abilities for `:suspend`
  # (upkeep time-counter removal and cast-on-last-counter-removed), stamping
  # provenance when granted by another object (`from_oid`, `from_opts`).
  @spec synthesize_suspend_triggers(term(), pos_integer(), term(), keyword()) :: [ability()]
  def synthesize_suspend_triggers(ab_id, line, from_oid, from_opts \\ []) do
    [
      %{
        id: {:keyword_trigger, ab_id, 0},
        line: line,
        kind: :triggered,
        event: {:step_begins, :upkeep},
        filter: :controller,
        source_zones: [:exile],
        condition: :is_suspended,
        targets: [],
        effect: {:modify_counters, :remove, :self, "time", 1},
        text:
          "At the beginning of your upkeep, if this card is suspended, remove a time counter from it."
      },
      %{
        id: {:keyword_trigger, ab_id, 1},
        line: line,
        kind: :triggered,
        event: :last_time_counter_removed,
        filter: :self,
        source_zones: [:exile],
        targets: [],
        effect: {:suspend_cast_trigger, :self},
        text:
          "When the last time counter is removed from this card, if it's exiled, you may play it without paying its mana cost if able."
      }
    ]
    |> Enum.map(&stamp_keyword_provenance(&1, from_oid, from_opts))
  end

  @doc false
  # Synthesizes the runtime `:triggered`, `:replacement`, or `:activated` ability
  # map(s) for a single keyword entry, stamping provenance (`from_object_id`,
  # `from_entity_id`, `from_line`) when granted by a continuous effect in
  # `Preme.Layers`.
  @spec synthesize_single_keyword_trigger(term(), term(), pos_integer(), term(), keyword()) ::
          [ability()]
  def synthesize_single_keyword_trigger(kw, trig_id, line, from_oid, from_opts \\ [])

  # CR 702.108a–b: Prowess triggers whenever its controller casts a noncreature spell.
  def synthesize_single_keyword_trigger(:prowess, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :cast_spell,
      filter: {:predicate, {:and, [:spell, {:not, {:type, :creature}}, {:controller, :you}]}},
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :self,
           modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
         }},
      source_zones: [:battlefield],
      text: "Prowess"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.83a–b: Exalted triggers whenever a creature you control attacks alone.
  def synthesize_single_keyword_trigger(:exalted, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :attacks_alone,
      filter: {:predicate, {:and, [:permanent, {:type, :creature}, {:controller, :you}]}},
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :triggering_object,
           modifications: [{:layer7c, {:modify_pt, {1, 1}}}]
         }},
      source_zones: [:battlefield],
      text: "Exalted"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.23: one trigger per instance, regardless of the number of blockers.
  # Registration evaluates both deltas once and fixes them for the turn.
  def synthesize_single_keyword_trigger({:rampage, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    bonus = {:mul, n, {:max, 0, {:sub, :source_blocker_count, 1}}}

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :becomes_blocked,
      filter: :self,
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :self,
           modifications: [{:layer7c, {:modify_pt, {bonus, bonus}}}]
         }},
      source_zones: [:battlefield],
      text: "Rampage #{n}"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.45a–b: Bushido N triggers whenever this creature blocks or becomes blocked.
  def synthesize_single_keyword_trigger({:bushido, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: {:any_of, [:blocks, :becomes_blocked]},
      filter: :self,
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :self,
           modifications: [{:layer7c, {:modify_pt, {n, n}}}]
         }},
      source_zones: [:battlefield],
      text: "Bushido #{n}"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.85a–c: Cascade triggers when this spell is cast on the stack.
  def synthesize_single_keyword_trigger(:cascade, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :cast_spell,
      filter: :self,
      effect: {:cascade, :triggering_object},
      source_zones: [:stack],
      text: "Cascade"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.157 / 702.175. The cast and the ETB trigger share the
  # same keyword instance ID. A copy of the permanent has no payment.
  def synthesize_single_keyword_trigger(
        {kind, cost} = keyword,
        trig_id,
        line,
        from_oid,
        from_opts
      )
      when kind in [:squad, :offspring] do
    exceptions = if kind == :offspring, do: %{set_pt: {1, 1}}, else: %{}
    count = if kind == :squad, do: {:entry_copy_count, trig_id}, else: 1

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      entry_copy_cost: {kind, cost},
      effect: {:create_token, :controller, {:copy_of, :self, exceptions}, count, %{}},
      source_zones: [:battlefield],
      text: RulesText.format_keywords([keyword])
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.78 / 702.153. One optional additional cost is linked to
  # each instance. Only the original cast can trigger the copy.
  def synthesize_single_keyword_trigger(keyword, trig_id, line, from_oid, from_opts)
      when is_copy_keyword(keyword) do
    text =
      case keyword do
        :conspire -> "Conspire"
        {:casualty, n} -> "Casualty #{n}"
      end

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :cast_spell,
      filter: :self,
      copy_cost: keyword,
      effect: {:copy_spell, :triggering_object, %{count: 1, new_targets?: true}},
      source_zones: [:stack],
      text: text
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.40a–b: Storm triggers when this spell is cast on the stack, copying it for each
  # spell cast before it this turn by any player.
  def synthesize_single_keyword_trigger(:storm, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :cast_spell,
      filter: :self,
      effect:
        {:copy_spell, :triggering_object,
         %{count: {:spells_cast_before_this_turn, :any_player, :any}, new_targets?: true}},
      source_zones: [:stack],
      text: "Storm"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.46a–b: Soulshift N triggers when this permanent dies, targeting a Spirit card
  # with mana value N or less in its controller's graveyard for optional return to hand.
  def synthesize_single_keyword_trigger({:soulshift, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n >= 0 do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :dies,
      filter: :self,
      targets: [
        %TargetSpec{
          id: :t1,
          filter:
            {:and,
             [
               :card,
               {:subtype, "Spirit"},
               {:mana_value_cmp, :lte, n},
               {:in_zone, :your_graveyard}
             ]},
          count: 1
        }
      ],
      effect: {:may, :controller, {:move_zone, {:slot, :t1}, :hand, %{}}},
      source_zones: [:battlefield],
      text: "Soulshift #{n}"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.21a: Ward triggers whenever this permanent becomes the target of a
  # spell or ability an opponent controls.
  def synthesize_single_keyword_trigger({:ward, costs}, trig_id, line, from_oid, from_opts)
      when is_list(costs) and costs != [] do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :becomes_targeted,
      filter: :self,
      source_controller: :opponent,
      effect: {:counter_unless_pays, :triggering_player, costs, :triggering_object},
      source_zones: [:battlefield],
      text: RulesText.format_keywords([{:ward, costs}])
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.122a: Crew N synthesizes an activated ability on `:battlefield`,
  # retaining card-text `line` and removed by Layer 6 `:lose_all_abilities`.
  def synthesize_single_keyword_trigger({:crew, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    base = %{
      id: trig_id,
      line: line,
      kind: :activated,
      cost: [{:tap_creatures_total_power, n}],
      targets: [],
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :self,
           modifications: [
             {:layer4,
              {:type_change, %{card_types: {:add, [:artifact, :creature]}, subtypes: :keep}}}
           ]
         }},
      source_zones: [:battlefield],
      text: "Crew #{n}"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.25a–b: Flanking triggers whenever this creature becomes blocked by a creature
  # without flanking (checked at trigger time only, not intervening-if), giving each such
  # blocker -1/-1 until end of turn. Multiple instances trigger separately.
  def synthesize_single_keyword_trigger(:flanking, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :becomes_blocked_by,
      filter: :self,
      other_filter: {:not, {:keyword, :flanking}},
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :triggering_object,
           modifications: [{:layer7c, {:modify_pt, {-1, -1}}}]
         }},
      source_zones: [:battlefield],
      text: "Flanking"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.54a / CR 702.54c / CR 614.1c: Bloodthirst N synthesizes one self-ETB
  # replacement per keyword instance so multiple instances (including granted
  # instances via CR 400.7a) apply separately and Layer 6 ability removal strips them.
  def synthesize_single_keyword_trigger({:bloodthirst, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    base = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, "+1/+1", {:bloodthirst, n}}],
      text: "Bloodthirst #{n}"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.156a / 107.3m. The draw tests the spell's X even if another
  # replacement changes how many counters are actually placed.
  def synthesize_single_keyword_trigger(:ravenous, trig_id, line, from_oid, from_opts) do
    entry = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, "+1/+1", :x}],
      text: "Ravenous"
    }

    draw = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      condition: {:cmp, :gte, :x, 5},
      targets: [],
      effect: {:draw_cards, :controller, 1},
      source_zones: [:battlefield],
      text: "Ravenous"
    }

    Enum.map([draw, entry], &stamp_keyword_provenance(&1, from_oid, from_opts))
  end

  # CR 702.82a. Each instance makes its own sacrifice choice.
  def synthesize_single_keyword_trigger({:devour, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    entry = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: {:devour, n},
      text: "Devour #{n}"
    }

    [stamp_keyword_provenance(entry, from_oid, from_opts)]
  end

  # CR 702.44d. Preserve each instance as its own entry replacement.
  def synthesize_single_keyword_trigger(:sunburst, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, :sunburst, :colors_spent}],
      text: "Sunburst"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.54b–c / CR 614.1c: Bloodthirst X synthesizes a self-ETB replacement
  # placing X +1/+1 counters based on opponent life loss this turn.
  def synthesize_single_keyword_trigger(:bloodthirst_x, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, "+1/+1", {:bloodthirst, :x}}],
      text: "Bloodthirst X"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.92a, 702.163a. Bind this creation's events so replacements
  # can change the number of hosts. Both steps precede state-based actions.
  def synthesize_single_keyword_trigger(keyword, trig_id, line, from_oid, from_opts)
      when keyword in [:living_weapon, :for_mirrodin] do
    token =
      case keyword do
        :living_weapon ->
          %{
            types: [:creature],
            subtypes: ["Phyrexian", "Germ"],
            colors: [:black],
            power: 0,
            toughness: 0
          }

        :for_mirrodin ->
          %{types: [:creature], subtypes: ["Rebel"], colors: [:red], power: 2, toughness: 2}
      end

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      effect:
        {:let, :tokens, {:create_token, :controller, {:custom, token, []}, 1},
         {:attach, :self, {:created_tokens, {:var, :tokens}}}},
      source_zones: [:battlefield],
      text: Preme.RulesText.format_keywords([keyword])
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.154 / 608.2h / 107.1b. The helper is the event object. Read
  # its current power (or last known power) when this trigger resolves.
  def synthesize_single_keyword_trigger(:enlist, trig_id, line, from_oid, from_opts) do
    bonus = {:max, 0, {:object_stat, :power, :triggering_object}}

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enlist,
      filter: :self,
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: :self,
           modifications: [{:layer7c, {:modify_pt, {bonus, 0}}}]
         }},
      source_zones: [:battlefield],
      text: "Enlist"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.91: lock in the other attacking creatures on resolution, including
  # any that entered attacking since attackers were declared.
  def synthesize_single_keyword_trigger(:battle_cry, trig_id, line, from_oid, from_opts) do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :attacks,
      filter: :self,
      effect:
        {:register_effect, :continuous,
         %{
           duration: :until_end_of_turn,
           target: {:objects_in, :battlefield, {:and, [:other, {:type, :creature}, :attacking]}},
           modifications: [{:layer7c, {:modify_pt, {1, 0}}}]
         }},
      source_zones: [:battlefield],
      text: "Battle cry"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.134. Power and attacking status are targeting restrictions,
  # checked both when the trigger goes on the stack and on resolution.
  def synthesize_single_keyword_trigger(:mentor, trig_id, line, from_oid, from_opts) do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :attacks,
      filter: :self,
      targets: [
        %TargetSpec{
          id: :t1,
          filter:
            {:and,
             [
               :permanent,
               {:type, :creature},
               :attacking,
               {:stat_cmp, :power, :lt, {:source_stat, :power}}
             ]},
          count: 1
        }
      ],
      effect: {:modify_counters, :add, {:slot, :t1}, "+1/+1", 1},
      source_zones: [:battlefield],
      text: "Mentor"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.181a. Each instance creates one simultaneous token batch.
  def synthesize_single_keyword_trigger({:mobilize, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :attacks,
      filter: :self,
      effect: {:mobilize, n},
      source_zones: [:battlefield],
      text: "Mobilize #{n}"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.116a-b. Each instance triggers on declaring this attacker.
  def synthesize_single_keyword_trigger(:myriad, trig_id, line, from_oid, from_opts) do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :attacks,
      filter: :self,
      effect: {:myriad},
      source_zones: [:battlefield],
      text: "Myriad"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.100a,d. The controller check belongs to the entry event.
  # Recheck only the size comparison when each instance resolves.
  def synthesize_single_keyword_trigger(:evolve, trig_id, line, from_oid, from_opts) do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: {:predicate, {:and, [{:type, :creature}, {:controller, :you}]}},
      condition: :evolve_larger,
      effect: {:modify_counters, :add, :self, "+1/+1", 1},
      source_zones: [:battlefield],
      text: "Evolve"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.112a-c. Becoming renowned is independent of the number of
  # counters actually placed, including when a replacement places none.
  def synthesize_single_keyword_trigger({:renown, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: {:damage, {:combat, :player}},
      filter: :self,
      condition: :not_renowned,
      effect: {:seq, [{:modify_counters, :add, :self, "+1/+1", n}, {:become_renowned, :self}]},
      source_zones: [:battlefield],
      text: "Renown #{n}"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.135. A separate trigger for each instance uses the last controller.
  def synthesize_single_keyword_trigger({:afterlife, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    spirit = %{
      types: [:creature],
      subtypes: ["Spirit"],
      colors: [:white, :black],
      power: 1,
      toughness: 1
    }

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :dies,
      filter: :self,
      effect: {:create_token, :controller, {:custom, spirit, [:flying]}, n},
      source_zones: [:battlefield],
      text: "Afterlife #{n}"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.123 and 118.12. Putting counters on the original permanent is
  # an optional cost at resolution. If it cannot be paid, create Servos.
  def synthesize_single_keyword_trigger({:fabricate, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    servo = %{
      types: [:artifact, :creature],
      subtypes: ["Servo"],
      colors: [],
      power: 1,
      toughness: 1
    }

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      effect:
        {:may_pay_cost, :controller, [{:add_counters, :self, "+1/+1", n}],
         %{if_paid: nil, if_not_paid: {:create_token, :controller, {:custom, servo, []}, n}}},
      source_zones: [:battlefield],
      text: "Fabricate #{n}"
    }

    [stamp_keyword_provenance(trigger, from_oid, from_opts)]
  end

  # CR 702.32a, 702.63a: keep the components of each printed keyword
  # together for projection, as for Modular. Each trigger carries its
  # own effect and receives a separate trigger ID when it fires.
  def synthesize_single_keyword_trigger({kw, n}, trig_id, line, from_oid, from_opts)
      when kw in [:fading, :vanishing] and is_integer(n) and n > 0 do
    {counter, text} =
      case kw do
        :fading -> {"fade", "Fading #{n}"}
        :vanishing -> {"time", "Vanishing #{n}"}
      end

    entry = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, counter, n}],
      text: text
    }

    trigger = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: {:step_begins, :upkeep},
      filter: :controller,
      source_zones: [:battlefield],
      targets: [],
      text: text
    }

    has_counter = {:matches, :self, {:has_counter, counter}}
    remove = {:modify_counters, :remove, :self, counter, 1}

    abilities =
      case kw do
        :fading ->
          # Fading checks only on resolution, even at zero counters.
          upkeep = Map.put(trigger, :effect, {:if, has_counter, remove, {:sacrifice, :self}})
          [upkeep, entry]

        :vanishing ->
          # The intervening condition belongs only to upkeep. Adding a
          # counter after the last one was removed cannot undo that event.
          upkeep = Map.merge(trigger, %{condition: has_counter, effect: remove})

          last =
            Map.merge(trigger, %{
              event: :last_time_counter_removed,
              filter: :self,
              effect: {:sacrifice, :self}
            })

          [upkeep, last, entry]
      end

    Enum.map(abilities, &stamp_keyword_provenance(&1, from_oid, from_opts))
  end

  # CR 702.58. "Another creature" is tested only at entry. The
  # intervening condition is checked again as the trigger resolves.
  def synthesize_single_keyword_trigger({:graft, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    entry = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, "+1/+1", n}],
      text: "Graft #{n}"
    }

    transfer = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: {:predicate, {:and, [:other, {:type, :creature}]}},
      condition: {:matches, :self, {:has_counter, "+1/+1"}},
      targets: [],
      effect: {:may, :controller, {:move_counter, :self, :triggering_object, "+1/+1"}},
      source_zones: [:battlefield],
      text: "Graft #{n}"
    }

    Enum.map([transfer, entry], &stamp_keyword_provenance(&1, from_oid, from_opts))
  end

  # CR 702.43a: Modular has an entry replacement and a separate targeted death trigger.
  def synthesize_single_keyword_trigger({:modular, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    entry = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: [{:counters, "+1/+1", n}],
      text: "Modular #{n}"
    }

    death = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :dies,
      filter: :self,
      targets: [
        %TargetSpec{
          id: :t1,
          filter: {:and, [:permanent, {:type, :artifact}, {:type, :creature}]},
          count: 1
        }
      ],
      effect:
        {:may, :controller,
         {:modify_counters, :add, {:slot, :t1}, "+1/+1", {:lki_counter_count, :self, "+1/+1"}}},
      source_zones: [:battlefield],
      text: "Modular #{n}"
    }

    # Both parts share one printed keyword identity. Project the targeted trigger first.
    Enum.map([death, entry], &stamp_keyword_provenance(&1, from_oid, from_opts))
  end

  # CR 702.79a: Persist triggers when this permanent is put into a graveyard from the
  # battlefield if it had no -1/-1 counters on it (checked via pre-SBA LKI per CR 603.10a /
  # CR 704.8), returning it under its owner's control with a -1/-1 counter on it (CR 400.7e).
  def synthesize_single_keyword_trigger(:persist, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :dies,
      filter: :self,
      condition: {:not, {:lki_matches, :self, {:has_counter, "-1/-1"}}},
      effect:
        {:move_zone, :triggering_object, :battlefield,
         %{controller: :owner, from: :graveyard, counters: [{"-1/-1", 1}]}},
      source_zones: [:battlefield],
      text: "Persist"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.93a: Undying triggers when this permanent is put into a graveyard from the
  # battlefield if it had no +1/+1 counters on it (checked via pre-SBA LKI per CR 603.10a /
  # CR 704.8), returning it under its owner's control with a +1/+1 counter on it (CR 400.7e).
  def synthesize_single_keyword_trigger(:undying, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :dies,
      filter: :self,
      condition: {:not, {:lki_matches, :self, {:has_counter, "+1/+1"}}},
      effect:
        {:move_zone, :triggering_object, :battlefield,
         %{controller: :owner, from: :graveyard, counters: [{"+1/+1", 1}]}},
      source_zones: [:battlefield],
      text: "Undying"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.98a / CR 614.1c: Unleash's optional ETB +1/+1 counter replacement
  # (its blocking restriction while a +1/+1 counter is present is enforced in combat).
  def synthesize_single_keyword_trigger(:unleash, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: {:optional, :unleash, [{:counters, "+1/+1", 1}], []},
      text: "Unleash"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.136a / CR 614.1c: Riot's optional ETB replacement choosing either a
  # +1/+1 counter or haste.
  def synthesize_single_keyword_trigger(:riot, trig_id, line, from_oid, from_opts) do
    base = %{
      id: trig_id,
      line: line,
      kind: :replacement,
      event: :enters_battlefield,
      applies_to: :self,
      replace_with: {:optional, :riot, [{:counters, "+1/+1", 1}], [{:grant, :haste}]},
      text: "Riot"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  # CR 702.165a–d: Backup N triggers when this creature enters, targeting a creature to put
  # N +1/+1 counters on it and (if another creature) grant printed abilities below backup.
  def synthesize_single_keyword_trigger({:backup, n}, trig_id, line, from_oid, from_opts)
      when is_integer(n) and n > 0 do
    base = %{
      id: trig_id,
      line: line,
      kind: :triggered,
      event: :enters_battlefield,
      filter: :self,
      targets: [
        %TargetSpec{
          id: :t1,
          filter: {:and, [:permanent, {:type, :creature}]},
          count: 1
        }
      ],
      effect: {:backup_resolve, n, {:slot, :t1}},
      source_zones: [:battlefield],
      text: "Backup #{n}"
    }

    [stamp_keyword_provenance(base, from_oid, from_opts)]
  end

  def synthesize_single_keyword_trigger(_kw, _trig_id, _line, _from_oid, _from_opts), do: []

  defp stamp_keyword_provenance(ab, nil, _from_opts), do: ab

  defp stamp_keyword_provenance(ab, from_oid, from_opts) do
    ab
    |> Map.put(:from_object_id, from_oid)
    |> then(fn m ->
      case Keyword.get(from_opts, :from_entity_id) do
        nil -> m
        eid -> Map.put(m, :from_entity_id, eid)
      end
    end)
    |> then(fn m ->
      case Keyword.get(from_opts, :from_line) do
        nil -> m
        fl -> Map.put(m, :from_line, fl)
      end
    end)
  end

  @doc false
  # CR 305.6: An object with the `:land` card type and a basic land subtype has
  # the intrinsic mana ability `"{T}: Add {M}."` in every zone; per CR 113.6 it
  # functions only while on `:battlefield` (`source_zones: [:battlefield]`).
  # `_zone` is ignored because existence does not depend on the object's zone.
  @spec intrinsic_land_abilities(Zones.zone_key(), [CardDefinition.card_type()], [String.t()]) ::
          [ability()]
  def intrinsic_land_abilities(_zone, types, subtypes) do
    if :land in types do
      subtypes
      |> Enum.uniq()
      |> Enum.flat_map(&intrinsic_land_ability_for_subtype/1)
    else
      []
    end
  end

  defp intrinsic_land_ability_for_subtype(subtype) do
    case Map.fetch(@basic_land_mana, subtype) do
      {:ok, mana_type} ->
        [
          %{
            id: {:intrinsic_mana, subtype},
            line: 1,
            kind: :activated,
            source: :intrinsic,
            source_zones: [:battlefield],
            targets: [],
            cost: [:tap],
            effect: {:add_mana, mana_type, 1},
            text: "{T}: Add {#{mana_type}}."
          }
        ]

      :error ->
        []
    end
  end

  @doc false
  # CR 122.1a: Parses any general `±X/±Y` P/T counter kind string.
  @spec parse_pt_counter(term()) :: {:ok, integer(), integer()} | :not_pt
  def parse_pt_counter(kind) when is_binary(kind) do
    case Regex.run(~r/^([+-]\d+)\/([+-]\d+)$/, kind) do
      [_, dp_str, dt_str] ->
        {:ok, String.to_integer(dp_str), String.to_integer(dt_str)}

      _ ->
        :not_pt
    end
  end

  def parse_pt_counter(_), do: :not_pt

  @doc false
  # CR 122.1a: Canonical matching-sign non-zero `+X/+Y` or `-X/-Y` P/T counter string.
  @spec valid_nonstandard_pt_counter?(term()) :: boolean()
  def valid_nonstandard_pt_counter?(kind) when is_binary(kind) do
    Regex.match?(
      ~r/\A(?:\+(?:0|[1-9][0-9]*)\/\+(?:0|[1-9][0-9]*)|-(?:0|[1-9][0-9]*)\/-(?:0|[1-9][0-9]*))\z/,
      kind
    ) and kind not in ["+0/+0", "-0/-0"]
  end

  def valid_nonstandard_pt_counter?(_), do: false

  # CR 122.1b–j special-rules counters, player-only counters, and English stop words
  # explicitly excluded from the open permanent marker-counter validator so no card
  # compiles silently without its rules semantics.
  @excluded_permanent_counters MapSet.new([
                                 # CR 122.1b keyword counters
                                 "flying",
                                 "first",
                                 "double",
                                 "strike",
                                 "first strike",
                                 "double strike",
                                 "deathtouch",
                                 "decayed",
                                 "exalted",
                                 "haste",
                                 "hexproof",
                                 "indestructible",
                                 "lifelink",
                                 "menace",
                                 "reach",
                                 "shadow",
                                 "trample",
                                 "vigilance",
                                 # CR 122.1c, g–j special-rules counters
                                 "shield",
                                 "defense",
                                 "finality",
                                 "rad",
                                 "hone",
                                 # Player-only counters
                                 "poison",
                                 "energy",
                                 "experience",
                                 "ticket",
                                 "acorn",
                                 "blight",
                                 # English stop words / determiners / quantifiers
                                 "a",
                                 "an",
                                 "the",
                                 "one",
                                 "two",
                                 "three",
                                 "four",
                                 "five",
                                 "six",
                                 "seven",
                                 "eight",
                                 "nine",
                                 "ten",
                                 "more",
                                 "less",
                                 "fewer",
                                 "those",
                                 "these",
                                 "that",
                                 "this",
                                 "all",
                                 "no",
                                 "any",
                                 "each",
                                 "every",
                                 "many",
                                 "much",
                                 "some",
                                 "its",
                                 "their",
                                 "your",
                                 "his",
                                 "her",
                                 "of",
                                 "on",
                                 "in",
                                 "to",
                                 "for",
                                 "with",
                                 "from",
                                 "by",
                                 "as",
                                 "at",
                                 "or",
                                 "and",
                                 "x",
                                 "additional",
                                 "extra",
                                 "same",
                                 "other",
                                 "another",
                                 "different",
                                 "kind",
                                 "kinds",
                                 "type",
                                 "types",
                                 "counter",
                                 "counters",
                                 "number",
                                 "total",
                                 "half",
                                 "twice"
                               ])

  @builtin_permanent_counters MapSet.new(["+1/+1", "-1/-1", "stun", "loyalty"])
  @builtin_player_counters MapSet.new(["poison", "energy"])
  @marker_counter_re ~r/\A[a-z][a-z-]*\z/

  @doc """
  CR 122.1: Returns `true` if `kind` is a supported permanent counter kind (built-in
  `+1/+1`, `-1/-1`, `stun`, `loyalty`, non-standard `±X/±Y`, or an open lowercase
  marker counter kind excluding CR 122.1b–j special-rules counters and stop words).
  """
  @spec valid_permanent_counter_kind?(term()) :: boolean()
  def valid_permanent_counter_kind?(kind) when is_binary(kind) do
    MapSet.member?(@builtin_permanent_counters, kind) or
      valid_nonstandard_pt_counter?(kind) or
      (Regex.match?(@marker_counter_re, kind) and
         not MapSet.member?(@excluded_permanent_counters, kind))
  end

  def valid_permanent_counter_kind?(_), do: false

  @doc "CR 122.1f / CR 107.14: Returns `true` if `kind` is a supported player counter kind."
  @spec valid_player_counter_kind?(term()) :: boolean()
  def valid_player_counter_kind?(kind) when is_binary(kind),
    do: MapSet.member?(@builtin_player_counters, kind)

  def valid_player_counter_kind?(_), do: false

  @doc """
  Returns `true` if `kind` is accepted by the template `:counter_kind` slot (any
  supported permanent counter kind plus `"poison"` for `player_gets_counters_plural`).
  """
  @spec valid_counter_kind_slot?(term()) :: boolean()
  def valid_counter_kind_slot?(kind) when is_binary(kind) do
    kind == "poison" or valid_permanent_counter_kind?(kind)
  end

  def valid_counter_kind_slot?(_), do: false

  # --- Structural CR 605.1a helpers ---

  defp loyalty_cost?(cost) when is_list(cost) do
    Enum.any?(cost, &match?({:loyalty, _}, &1))
  end

  defp loyalty_cost?(_), do: false

  defp effect_could_add_mana?(effect) do
    effect
    |> Op.reachable_ops()
    |> Enum.any?(fn
      {:add_mana, _} -> true
      {:add_mana, _, _} -> true
      {:add_mana, _, _, _} -> true
      {:add_mana_choice, _, _} -> true
      {:add_mana_choice, _, _, _} -> true
      # CR 106.6a: mana whose spending triggers a delayed ability is still added mana.
      {:add_mana_tracked, _, _, _} -> true
      _ -> false
    end)
  end

  defp cost_moves_library_card?(costs) when is_list(costs) do
    Enum.any?(costs, &cost_element_moves_library_card?/1)
  end

  defp cost_moves_library_card?(cost), do: cost_element_moves_library_card?(cost)

  # Bare atoms are checked against `@library_ops` for costs (e.g. `:mill`);
  # `moves_library_card?/1` checks tuple heads instead so step atoms such as
  # `:draw` in `{:step_begins, :draw}` do not produce false positives.
  defp cost_element_moves_library_card?(atom) when is_atom(atom),
    do: MapSet.member?(@library_ops, atom)

  defp cost_element_moves_library_card?(other), do: moves_library_card?(other)

  defp moves_library_card?({:move_zone, subj, dest, opts}) do
    from_lib? = is_map(opts) and library_zone_ref?(Map.get(opts, :from))

    from_lib? or library_zone_ref?(dest) or library_subject_ref?(subj) or
      moves_library_card?(subj) or moves_library_card?(dest)
  end

  defp moves_library_card?({:move_zone, subj, dest}) do
    library_zone_ref?(dest) or library_subject_ref?(subj) or
      moves_library_card?(subj) or moves_library_card?(dest)
  end

  defp moves_library_card?({:choose_and_move, _subj, from_zone, _pred, dest, _opts}) do
    library_zone_ref?(from_zone) or library_zone_ref?(dest)
  end

  defp moves_library_card?({:from_library, _}), do: true
  defp moves_library_card?({:to_library, _}), do: true

  # CR 605.1a: A continuous, replacement or prevention effect registered by the ability
  # doesn't itself move cards from/to a library during this ability's resolution.
  defp moves_library_card?({:register_effect, _kind, _spec}), do: false

  # CR 605.1a / CR 603.12: a reflexive trigger is a separate triggered ability, whereas
  # inline `if_paid` / `if_not_paid` branches execute as part of this ability's effect.
  defp moves_library_card?({:may_pay_cost, _subj, cost, {:reflexive_trigger, _body}}),
    do: cost_moves_library_card?(cost)

  defp moves_library_card?({:may_pay_cost, _subj, cost, branches}) when is_map(branches),
    do: cost_moves_library_card?(cost) or moves_library_card?(branches)

  defp moves_library_card?(list) when is_list(list), do: Enum.any?(list, &moves_library_card?/1)

  defp moves_library_card?(tuple) when is_tuple(tuple) and tuple_size(tuple) > 0 do
    case Preme.IR.EffectScope.classify(tuple) do
      # CR 605.1a / CR 603.7 / CR 114: nested abilities (delayed/reflexive triggers,
      # granted abilities, emblems, custom token specs, copy exceptions) are separate
      # abilities; only their outer evaluation arguments belong to this ability's effect.
      {:nested_ability, %{outer: outer}} ->
        Enum.any?(outer, &moves_library_card?/1)

      _ ->
        op = elem(tuple, 0)

        (is_atom(op) and MapSet.member?(@library_ops, op)) or
          tuple |> Tuple.to_list() |> Enum.any?(&moves_library_card?/1)
    end
  end

  defp moves_library_card?(map) when is_map(map) do
    map |> Map.values() |> Enum.any?(&moves_library_card?/1)
  end

  defp moves_library_card?(_), do: false

  defp library_zone_ref?(z)
       when z in [:library, :your_library, :owner_library, :library_top, :library_bottom],
       do: true

  defp library_zone_ref?({tag, _}) when tag in [:library, :library_top, :library_bottom], do: true
  defp library_zone_ref?(_), do: false

  defp library_subject_ref?({:objects_in, :library, _}), do: true
  defp library_subject_ref?({:objects_in, :your_library, _}), do: true
  defp library_subject_ref?({:objects_in, {:library, _}, _}), do: true
  defp library_subject_ref?({:library, _}), do: true
  defp library_subject_ref?(_), do: false
end
