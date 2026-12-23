defmodule Preme.Layers.Base do
  @moduledoc """
  Builds fast-path `%Preme.Characteristics{}` structs and initial layer working entries
  for `Preme.Layers`, and provides shared base-characteristic helpers used by
  `Preme.Layers`, `Preme.Layers.CardMeta`, and `Preme.Layers.ObjectCache`.

  ## Fast path vs. full layer pipeline

  * `fast_characteristics/1` computes final characteristics directly from a
    `%Preme.GameObject{}` when no continuous effects are active, combining cached
    `Preme.Layers.CardMeta` templates with face-down rules (CR 406.3a, CR 708.2,
    CR 702.37a, CR 702.168a), CR 305.6 intrinsic basic-land mana abilities, CR 122.1b
    keyword counters, CR 122.1a `±X/±Y` P/T counters, CR 702.109a dash haste, CR 702.73a
    changeling, CR 702.114a devoid, CR 702.103b bestow, CR 306.5 loyalty, CR 310.4
    defense, and CR 202.3e `{X}` mana value on the stack.
  * `initial_working_entry/1` builds the baseline map consumed by the full CR 613 layer
    pipeline in `Preme.Layers`, intentionally deferring intrinsic land abilities (post
    Layer 4), devoid color clearing (Layer 5), noncreature P/T clearing (post Layer 4),
    and counter-derived abilities and P/T (Layers 6 and 7c) to the pipeline passes.
    `entry_to_characteristics/1` converts the completed working entry back into a
    `%Preme.Characteristics{}` struct.
  """
  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.Layers.CardMeta
  alias Preme.ManaCost
  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes

  @empty_card_def %CardDefinition{oracle_id: "", name: "", layout: "normal"}

  # Exhaustive partition of `%Preme.GameObject.Meta{}` fields for the template fast-path
  # clause of `fast_characteristics/1`, verified by `test/preme/engine_cache_ratchets_test.exs`.
  @fast_char_meta_checked_fields [:copy_base, :dashed?, :face_down_kind]
  @fast_char_meta_ignored_fields [
    :convoked_by,
    :foretold_cost,
    :foretold_turn,
    :move_batch_id,
    :move_reason,
    :on_adventure_for,
    :plotted_turn,
    :renowned?,
    :snow_mana_spent,
    :turned_face_up_batch_id
  ]

  # Ratchet accessors read by `test/preme/engine_cache_ratchets_test.exs`.
  @doc false
  def fast_char_meta_checked_fields, do: @fast_char_meta_checked_fields

  @doc false
  def fast_char_meta_ignored_fields, do: @fast_char_meta_ignored_fields

  # CR 122.1b: Standard keyword counter names mapped to keyword atoms.
  @keyword_counter_map %{
    "flying" => :flying,
    "first strike" => :first_strike,
    "double strike" => :double_strike,
    "deathtouch" => :deathtouch,
    "decayed" => :decayed,
    "exalted" => :exalted,
    "haste" => :haste,
    "hexproof" => :hexproof,
    "indestructible" => :indestructible,
    "lifelink" => :lifelink,
    "menace" => :menace,
    "reach" => :reach,
    "shadow" => :shadow,
    "trample" => :trample,
    "vigilance" => :vigilance
  }

  # CR 122.1b / CR 702.11d: Quality predicates for "hexproof from [quality]" keyword counters.
  @hexproof_from_qualities Preme.QualityPredicates.hexproof(:counter)

  @doc """
  Transforms `chars` into its bestowed Aura characteristics (CR 702.103b, CR 702.103d).

  Removes `:creature` and uncorrelated creature subtypes, appends `"Aura"`, adds
  `Enchant creature` (unless an `:enchant` ability is already present), inserts
  `:enchant` into `keywords`, and preserves `mana_value` and non-creature types and
  abilities. Delegated publicly from `Preme.Layers.apply_bestow_characteristics/1`.
  """
  @spec apply_bestow_characteristics(Characteristics.t()) :: Characteristics.t()
  def apply_bestow_characteristics(%Characteristics{} = chars) do
    {types, subtypes, abilities, keywords} =
      apply_bestow_fields(chars.types, chars.subtypes, chars.abilities, chars.keywords)

    %{chars | types: types, subtypes: subtypes, abilities: abilities, keywords: keywords}
  end

  defp apply_bestow_fields(types, subtypes, abilities, keywords) do
    next_types = List.delete(types, :creature)

    next_subtypes =
      subtypes
      |> Subtypes.prune_uncorrelated(next_types)
      |> append_unique("Aura")

    enchant_ab = %{
      id: :bestow_enchant,
      line: 1,
      kind: :enchant,
      filter: {:and, [:permanent, {:type, :creature}]},
      text: "Enchant creature"
    }

    next_abilities =
      if Enum.any?(abilities, &(&1.kind == :enchant)),
        do: abilities,
        else: abilities ++ [enchant_ab]

    next_keywords = MapSet.put(keywords, :enchant)
    {next_types, next_subtypes, next_abilities, next_keywords}
  end

  defp append_unique(list, item) do
    if item in list, do: list, else: list ++ [item]
  end

  @doc """
  Computes `%Preme.Characteristics{}` directly from `obj` without running the full CR 613
  layer pipeline.

  Handles four cases:

  1. Face-down exiled cards return empty nameless characteristics (CR 406.3a, CR 109.3,
     CR 202.3a).
  2. Face-down spells and permanents on `:stack` or `:battlefield` use
     `face_down_base_definition/1` plus any keyword or P/T counters (CR 708.2,
     CR 702.37a, CR 702.168a).
  3. Counterless, non-stack, non-bestowed, face-up objects (and non-dashed battlefield
     permanents) reuse the pre-built `bf_chars` or `off_chars` template from
     `Preme.Layers.CardMeta`, overriding only `controller_id`.
  4. All other face-up objects derive characteristics from `Preme.Layers.CardMeta` and
     layer on keyword counters (CR 122.1b), dash haste (CR 702.109a), bestow
     transformation (CR 702.103b), `±X/±Y` P/T counters (CR 122.1a), battlefield loyalty
     and defense counters (CR 306.5, CR 310.4), and `{X}` mana value on `:stack`
     (CR 202.3e).
  """
  @spec fast_characteristics(GameObject.t()) :: Characteristics.t()
  # CR 406.3a / CR 109.3 / CR 202.3a: A card exiled face down has no characteristics.
  def fast_characteristics(%GameObject{zone: :exile, face_down?: true} = obj) do
    %Characteristics{
      name: "",
      names: [],
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: [],
      subtypes: [],
      colors: [],
      power: nil,
      toughness: nil,
      loyalty: nil,
      defense: nil,
      keywords: MapSet.new(),
      abilities: [],
      controller_id: obj.owner_id
    }
  end

  # CR 708.2 / CR 702.37a / CR 702.168a: Face-down spell or permanent on `:stack` or
  # `:battlefield` is a 2/2 colorless nameless creature with no subtypes, no mana cost,
  # and no abilities (except copiable `ward {2}` for `:disguise`).
  def fast_characteristics(%GameObject{zone: zone, face_down?: true} = obj)
      when zone in [:stack, :battlefield] do
    base = face_down_base_definition(obj.meta.face_down_kind)
    types = base.types

    {keywords, kw_counter_abilities} =
      apply_keyword_counters_fast(obj, extract_base_keywords(base.abilities))

    keyword_triggers = Characteristics.synthesize_keyword_triggers(base.abilities)
    abilities = base.abilities ++ keyword_triggers ++ kw_counter_abilities
    {power, toughness} = fast_pt(obj, types, base)

    %Characteristics{
      name: "",
      names: [],
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: types,
      subtypes: [],
      colors: [],
      power: power,
      toughness: toughness,
      loyalty: nil,
      defense: nil,
      keywords: keywords,
      abilities: abilities,
      controller_id: obj.controller_id
    }
  end

  # Template fast path: counterless face-up objects outside `:stack` (and not dashed on
  # `:battlefield`) match `CardMeta`'s pre-built templates verbatim except for `controller_id`.
  def fast_characteristics(
        %GameObject{
          zone: zone,
          face_down?: false,
          bestowed?: false,
          counters: counters,
          active_face: active_face,
          meta: %{dashed?: dashed?}
        } = obj
      )
      when zone != :stack and map_size(counters) == 0 and (zone != :battlefield or not dashed?) do
    raw_base = GameObject.effective_copy_base(obj) || @empty_card_def
    meta = CardMeta.fetch(raw_base, zone, active_face)
    template = if zone == :battlefield, do: meta.bf_chars, else: meta.off_chars
    %{template | controller_id: obj.controller_id}
  end

  def fast_characteristics(%GameObject{} = obj) do
    raw_base = GameObject.effective_copy_base(obj) || @empty_card_def
    meta = CardMeta.fetch(raw_base, obj.zone, obj.active_face)
    base = meta.eff_base
    types = base.types
    {keywords, kw_abs} = apply_keyword_counters_fast(obj, meta.keywords)
    {keywords, dash_abs} = apply_dash_haste_fast(obj, base.abilities, keywords)
    subtypes = fast_subtypes(meta, base, types, keywords, kw_abs, dash_abs)
    colors = fast_colors(meta, base, keywords, kw_abs, dash_abs)
    base_abilities = meta.base_abilities ++ kw_abs ++ dash_abs

    {types, subtypes, abilities, keywords, intrinsic} =
      maybe_apply_bestow_fast(obj, types, subtypes, base_abilities, keywords, meta.intrinsic)

    {power, toughness} = fast_pt_normalized(obj, types, meta.norm_power, meta.norm_toughness)
    loyalty = effective_loyalty(obj, types, base.loyalty)

    %Characteristics{
      name: base.name,
      names: meta.split_names,
      mana_cost: base.mana_cost,
      mana_value: effective_mana_value(obj, base),
      supertypes: base.supertypes,
      types: types,
      subtypes: subtypes,
      colors: colors,
      power: power,
      toughness: toughness,
      loyalty: loyalty,
      defense: effective_defense(obj, types, base.defense),
      keywords: keywords,
      abilities: abilities ++ intrinsic,
      controller_id: obj.controller_id
    }
  end

  # CR 702.109a: A permanent cast for its dash cost has haste while on the battlefield.
  defp apply_dash_haste_fast(
         %GameObject{zone: :battlefield, meta: %{dashed?: true}} = obj,
         abilities,
         keywords
       ) do
    case Enum.find(abilities, &match?(%{kind: :dash}, &1)) do
      nil ->
        {keywords, []}

      dash_ab ->
        {MapSet.put(keywords, :haste),
         [
           %{
             id: {:granted_keyword, {:static, obj.object_id, Map.get(dash_ab, :id)}, 0},
             line: nil,
             kind: :keyword,
             keywords: [:haste],
             granted?: true
           }
         ]}
    end
  end

  # CR 702.109a: A permanent cast for its dash cost has haste while on the battlefield.
  defp apply_dash_haste_fast(_obj, _abilities, keywords), do: {keywords, []}

  defp fast_subtypes(meta, _base, _types, _keywords, [], []), do: meta.subtypes

  defp fast_subtypes(_meta, base, types, keywords, _kw_abs, _dash_abs),
    do: apply_changeling_cda(base.subtypes, types, keywords)

  defp fast_colors(meta, _base, _keywords, [], []), do: meta.colors

  defp fast_colors(_meta, base, keywords, _kw_abs, _dash_abs),
    do: apply_devoid_cda(base.colors, keywords)

  defp maybe_apply_bestow_fast(
         %GameObject{bestowed?: true, zone: zone},
         types,
         subtypes,
         base_abilities,
         keywords,
         _intrinsic
       )
       when zone in [:stack, :battlefield] do
    {t2, st2, ab2, kw2} = apply_bestow_fields(types, subtypes, base_abilities, keywords)
    {t2, st2, ab2, kw2, Characteristics.intrinsic_land_abilities(zone, t2, st2)}
  end

  defp maybe_apply_bestow_fast(_obj, types, subtypes, base_abilities, keywords, intrinsic),
    do: {types, subtypes, base_abilities, keywords, intrinsic}

  @doc """
  Builds a synthetic `%Preme.CardDefinition{}` describing a face-down permanent or spell
  of `kind` (CR 708.2, CR 702.37a, CR 702.168a) using `Preme.FaceDown`.
  """
  def face_down_base_definition(kind) do
    fields = Preme.FaceDown.base_fields(kind, :permanent)

    struct!(
      CardDefinition,
      Map.merge(fields, %{
        oracle_id: Preme.FaceDown.oracle_id(kind, :permanent),
        layout: "normal",
        supported?: true
      })
    )
  end

  defp fast_pt_normalized(%GameObject{zone: :battlefield} = obj, types, norm_p, norm_t) do
    if :creature in types do
      # CR 208.5: A creature with no power or toughness value defaults each nil to 0.
      apply_pt_counters_fast(
        obj,
        types,
        default_creature_pt(norm_p),
        default_creature_pt(norm_t)
      )
    else
      # CR 208.3: A noncreature permanent has no power or toughness.
      {nil, nil}
    end
  end

  defp fast_pt_normalized(%GameObject{} = obj, types, norm_p, norm_t) do
    apply_pt_counters_fast(obj, types, norm_p, norm_t)
  end

  defp fast_pt(%GameObject{zone: :battlefield} = obj, types, base) do
    if :creature in types do
      # CR 208.5: A creature with no power or toughness value defaults each nil to 0.
      apply_pt_counters_fast(
        obj,
        types,
        base.power |> normalize_base_pt() |> default_creature_pt(),
        base.toughness |> normalize_base_pt() |> default_creature_pt()
      )
    else
      # CR 208.3: A noncreature permanent has no power or toughness.
      {nil, nil}
    end
  end

  defp fast_pt(%GameObject{} = obj, types, base) do
    apply_pt_counters_fast(
      obj,
      types,
      normalize_base_pt(base.power),
      normalize_base_pt(base.toughness)
    )
  end

  @doc """
  Builds the initial working entry map for `obj` before continuous effects are applied in
  `Preme.Layers`.

  For face-up objects, `subtypes` includes the printed changeling CDA while `colors`
  retains printed colors (Layer 5 applies devoid), `abilities` omits CR 305.6 intrinsic
  land abilities (refreshed after Layer 4), `power` and `toughness` keep normalized base
  values (noncreature permanent P/T is cleared after Layer 4), and counters are omitted
  (applied in Layers 6 and 7c).
  """
  # CR 406.3a / CR 109.3 / CR 202.3a: A card exiled face down has no characteristics.
  def initial_working_entry(%GameObject{zone: :exile, face_down?: true} = obj) do
    %{
      object_id: obj.object_id,
      kind: obj.kind,
      zone: obj.zone,
      owner_id: obj.owner_id,
      controller_id: obj.owner_id,
      name: "",
      names: [],
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: [],
      subtypes: [],
      colors: [],
      power: nil,
      toughness: nil,
      loyalty: nil,
      defense: nil,
      keywords: MapSet.new(),
      abilities: []
    }
  end

  # CR 708.2 / CR 702.37a / CR 702.168a: Face-down spell or permanent on `:stack` or `:battlefield`.
  def initial_working_entry(%GameObject{zone: zone, face_down?: true} = obj)
      when zone in [:stack, :battlefield] do
    base = face_down_base_definition(obj.meta.face_down_kind)
    keywords = extract_base_keywords(base.abilities)
    keyword_triggers = Characteristics.synthesize_keyword_triggers(base.abilities)

    %{
      object_id: obj.object_id,
      kind: obj.kind,
      zone: obj.zone,
      owner_id: obj.owner_id,
      controller_id: obj.controller_id,
      name: "",
      names: [],
      mana_cost: nil,
      mana_value: 0,
      supertypes: [],
      types: base.types,
      subtypes: [],
      colors: [],
      power: 2,
      toughness: 2,
      loyalty: nil,
      defense: nil,
      keywords: keywords,
      abilities: base.abilities ++ keyword_triggers
    }
  end

  def initial_working_entry(%GameObject{} = obj) do
    raw_base = GameObject.effective_copy_base(obj) || @empty_card_def
    meta = CardMeta.fetch(raw_base, obj.zone, obj.active_face)
    base = meta.eff_base
    split_names = meta.split_names
    keywords = meta.keywords
    subtypes = meta.subtypes
    base_abilities = meta.base_abilities

    {types, subtypes, abilities, keywords} =
      if obj.bestowed? and obj.zone in [:stack, :battlefield] do
        apply_bestow_fields(base.types, subtypes, base_abilities, keywords)
      else
        {base.types, subtypes, base_abilities, keywords}
      end

    # CR 305.6 intrinsic mana abilities are derived after layer 4 (`refresh_intrinsic/1`)
    # so type-changing effects can add or remove them and layer 6 can remove them.
    %{
      object_id: obj.object_id,
      kind: obj.kind,
      zone: obj.zone,
      owner_id: obj.owner_id,
      controller_id: obj.controller_id,
      name: base.name,
      names: split_names,
      mana_cost: base.mana_cost,
      mana_value: effective_mana_value(obj, base),
      supertypes: base.supertypes,
      types: types,
      subtypes: subtypes,
      colors: base.colors,
      power: meta.norm_power,
      toughness: meta.norm_toughness,
      loyalty: effective_loyalty(obj, types, base.loyalty),
      defense: effective_defense(obj, types, base.defense),
      keywords: keywords,
      abilities: abilities
    }
  end

  @doc """
  Projects a completed layer working entry map into a `%Preme.Characteristics{}` struct.
  """
  def entry_to_characteristics(entry) do
    %Characteristics{
      name: entry.name,
      names: Map.get(entry, :names),
      mana_cost: entry.mana_cost,
      mana_value: entry.mana_value,
      supertypes: entry.supertypes,
      types: entry.types,
      subtypes: entry.subtypes,
      colors: entry.colors,
      power: entry.power,
      toughness: entry.toughness,
      loyalty: entry.loyalty,
      defense: entry.defense,
      keywords: entry.keywords,
      abilities: entry.abilities,
      controller_id: entry.controller_id
    }
  end

  @doc """
  Applies the changeling characteristic-defining ability (CR 702.73a, CR 205.3d,
  CR 604.3), appending every missing CR 205.3m creature subtype when `:changeling` is in
  `keywords` and `types` includes `:creature` or `:kindred`.
  """
  def apply_changeling_cda(subtypes, types, keywords) do
    if MapSet.member?(keywords, :changeling) and (:creature in types or :kindred in types) do
      existing = MapSet.new(subtypes)
      extras = Enum.reject(CreatureTypes.all(), &MapSet.member?(existing, &1))
      subtypes ++ extras
    else
      subtypes
    end
  end

  @doc """
  Applies the devoid characteristic-defining ability (CR 702.114a, CR 604.3), returning
  `[]` when `:devoid` is in `keywords` and `colors` unchanged otherwise.
  """
  def apply_devoid_cda(colors, keywords) do
    if MapSet.member?(keywords, :devoid), do: [], else: colors
  end

  @doc """
  Returns the effective defense of `obj` (CR 310.4): the `"defense"` counter count for a
  battle on `:battlefield`, `printed` for a battle in any other zone, or `nil` for a
  non-battle.
  """
  def effective_defense(%GameObject{zone: :battlefield, counters: counters}, types, _printed) do
    if :battle in types, do: Map.get(counters, "defense", 0)
  end

  def effective_defense(_obj, types, printed) do
    if :battle in types, do: printed
  end

  @doc """
  Returns the effective loyalty of `obj` (CR 306.5, CR 306.5a, CR 306.5c): the `"loyalty"`
  counter count for a planeswalker on `:battlefield`, `printed` for a planeswalker in any
  other zone, or `nil` for a non-planeswalker.
  """
  def effective_loyalty(%GameObject{zone: :battlefield, counters: counters}, types, _printed) do
    if :planeswalker in types, do: Map.get(counters, "loyalty", 0), else: nil
  end

  def effective_loyalty(_obj, types, printed) do
    if :planeswalker in types, do: printed, else: nil
  end

  @doc """
  Enforces battlefield power and toughness presence rules (CR 208.3, CR 208.5).

  For a battlefield entry, defaults `nil` power or toughness on a creature to `0` and
  clears power and toughness on a noncreature permanent to `nil`. Off-battlefield entries
  are returned unchanged.
  """
  def clear_noncreature_permanent_pt(%{zone: :battlefield, types: types} = entry) do
    if :creature in types do
      %{
        entry
        | power: default_creature_pt(entry.power),
          toughness: default_creature_pt(entry.toughness)
      }
    else
      %{entry | power: nil, toughness: nil}
    end
  end

  def clear_noncreature_permanent_pt(entry), do: entry

  defp default_creature_pt(nil), do: 0
  defp default_creature_pt(v), do: v

  @doc """
  Normalizes dynamic `*` printed power or toughness tuples to integer baselines
  (CR 208.2a): `"*"` becomes `0`, `"N+*"` and `"*+N"` become `N`, unrecognized dynamic
  strings default to `0`, and non-dynamic values pass through unchanged.
  """
  def normalize_base_pt({:dynamic, "*"}), do: 0

  def normalize_base_pt({:dynamic, s}) when is_binary(s) do
    case Regex.run(~r/^(?:(\d+)\+\*|\*\+(\d+))$/, s) do
      [_, n] when n != "" -> String.to_integer(n)
      [_, "", n] when n != "" -> String.to_integer(n)
      _ -> 0
    end
  end

  def normalize_base_pt(v), do: v

  # CR 122.1a: Apply `±X/±Y` counters on battlefield creatures and cards that retain
  # counters in other zones.
  defp apply_pt_counters_fast(
         %GameObject{zone: zone, kind: kind, counters: counters},
         types,
         power,
         toughness
       )
       when (zone == :battlefield or kind == :card) and is_integer(power) and
              is_integer(toughness) and
              is_map(counters) and map_size(counters) > 0 do
    if :creature in types do
      Enum.reduce(counters, {power, toughness}, &accumulate_pt_counter_fast/2)
    else
      {power, toughness}
    end
  end

  # CR 122.1a: Apply `±X/±Y` counters on battlefield creatures and cards that retain
  # counters in other zones.
  defp apply_pt_counters_fast(_obj, _types, power, toughness), do: {power, toughness}

  defp accumulate_pt_counter_fast({ckind, count}, {p, t}) do
    case Characteristics.parse_pt_counter(ckind) do
      {:ok, dp, dt} when is_integer(count) and count > 0 ->
        {p + dp * count, t + dt * count}

      _ ->
        {p, t}
    end
  end

  # CR 122.1b: Apply keyword counters in `{counter_timestamp, kind}` order for deterministic
  # granted ability ordering, excluding face-down exiled cards (CR 406.3a).
  defp apply_keyword_counters_fast(
         %GameObject{
           object_id: oid,
           zone: zone,
           kind: kind,
           face_down?: face_down?,
           counters: counters
         } = obj,
         keywords
       )
       when (zone == :battlefield or (kind == :card and not (zone == :exile and face_down?))) and
              is_map(counters) and map_size(counters) > 0 do
    ts_map = obj.counter_timestamps || %{}

    counters
    |> Enum.sort_by(fn {ckind, _count} -> {Map.get(ts_map, ckind, obj.timestamp), ckind} end)
    |> Enum.reduce({keywords, []}, &apply_one_keyword_counter_fast(&1, oid, &2))
  end

  # CR 122.1b: Apply keyword counters in `{counter_timestamp, kind}` order for deterministic
  # granted ability ordering, excluding face-down exiled cards (CR 406.3a).
  defp apply_keyword_counters_fast(_obj, keywords), do: {keywords, []}

  defp apply_one_keyword_counter_fast({ckind, count}, oid, {kw_acc, ab_acc}) do
    case parse_keyword_counter(ckind) do
      {:ok, kw} when is_integer(count) and count > 0 ->
        reps = keyword_counter_multiplicity(kw, count)

        new_abs =
          Enum.flat_map(0..(reps - 1), &fast_keyword_counter_abilities(oid, ckind, kw, &1))

        {MapSet.put(kw_acc, kw), ab_acc ++ new_abs}

      _ ->
        {kw_acc, ab_acc}
    end
  end

  defp fast_keyword_counter_abilities(oid, ckind, kw, mod_idx) do
    key = {:kw_counter, oid, ckind}

    case Characteristics.synthesize_single_keyword_trigger(
           kw,
           {:granted_keyword_trigger, key, mod_idx},
           1,
           nil,
           []
         ) do
      [] ->
        [%{id: {:granted_keyword, key, mod_idx}, kind: :keyword, keywords: [kw], granted?: true}]

      trigs ->
        Enum.map(trigs, &(&1 |> Map.put(:granted?, true) |> Map.put(:line, nil)))
    end
  end

  @doc """
  Returns the number of ability instances granted by `count` keyword counters of type `kw`
  (CR 122.1b, CR 113.2c).

  Non-redundant triggered keywords (`:exalted`, `:decayed`) grant one instance per counter;
  all other keywords collapse to `1`.
  """
  def keyword_counter_multiplicity(kw, count) when kw in [:exalted, :decayed], do: count
  def keyword_counter_multiplicity(_kw, _count), do: 1

  @doc """
  Parses a keyword counter name into `{:ok, keyword_entry}` or `:error` (CR 122.1b,
  CR 702.11d).

  Recognizes standard keyword counter names and `"hexproof from <quality>"` variants
  (including compound `"and"` / `"and from"` quality lists and permanent subtypes).
  """
  def parse_keyword_counter(ckind) when is_binary(ckind) do
    case Map.fetch(@keyword_counter_map, ckind) do
      {:ok, _} = hit -> hit
      :error -> parse_keyword_counter_variant(ckind)
    end
  end

  def parse_keyword_counter(_), do: :error

  defp parse_keyword_counter_variant(ckind) do
    with [_, raw_quality] <- Regex.run(~r/\Ahexproof from (.+)\z/i, ckind),
         {:ok, pred} <- parse_hexproof_from_quality(String.trim(raw_quality)) do
      {:ok, {:hexproof_from, pred}}
    else
      _ -> :error
    end
  end

  defp parse_hexproof_from_quality(quality) do
    case String.split(quality, ~r/\s+and\s+(?:from\s+)?/i) do
      [single] -> parse_single_hexproof_quality(single)
      parts -> parse_compound_hexproof_qualities(parts)
    end
  end

  defp parse_compound_hexproof_qualities(parts) do
    parts
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case parse_single_hexproof_quality(String.trim(part)) do
        {:ok, pred} -> {:cont, {:ok, [pred | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, preds} -> {:ok, {:or, Enum.reverse(preds)}}
      :error -> :error
    end
  end

  defp parse_single_hexproof_quality(part) do
    case Map.fetch(@hexproof_from_qualities, String.downcase(part)) do
      {:ok, pred} -> {:ok, pred}
      :error -> parse_hexproof_from_subtype(part)
    end
  end

  defp parse_hexproof_from_subtype(part) do
    candidate =
      case Subtypes.singularize_permanent_subtype(part) do
        {:ok, _} = ok -> ok
        :error -> Subtypes.singularize_permanent_subtype(String.capitalize(part))
      end

    case candidate do
      {:ok, st} -> {:ok, {:subtype, st}}
      :error -> :error
    end
  end

  @doc """
  Returns the union of `ability_keywords/1` across all compiled abilities in `abilities`.
  """
  def extract_base_keywords(abilities) when is_list(abilities) do
    Enum.reduce(abilities, MapSet.new(), fn ab, acc ->
      MapSet.union(acc, ability_keywords(ab))
    end)
  end

  @doc """
  Returns the `MapSet` of keywords represented by a single compiled ability map.

  Extracts both explicit `:keyword` lines and structured keyword-backed abilities,
  including `:enchant` (CR 702.5), `:equip` (CR 702.6), `:cycling` and
  `{:typecycling, variant}` (CR 702.29), `:echo`, `:cumulative_upkeep`, `:unearth`,
  `:encore`, `:ninjutsu`, `:station`, `:kicker` (CR 702.33), `:flashback` (CR 702.34),
  `:bestow`, `:buyback`, `:dash`, `:morph`, `:megamorph`, `:disguise`, `:madness`,
  `:suspend`, `:foretell`, `:plot`, and `:affinity` (CR 702.41). Delegated publicly from
  `Preme.Layers.ability_keywords/1`.
  """
  @spec ability_keywords(map()) :: MapSet.t(term())
  def ability_keywords(%{kind: :keyword, keywords: kws}) when is_list(kws),
    do: MapSet.new(kws)

  def ability_keywords(%{kind: :enchant}), do: MapSet.new([:enchant])
  def ability_keywords(%{kind: :activated, equip?: true}), do: MapSet.new([:equip])

  def ability_keywords(%{
        kind: :activated,
        cycling?: true,
        effect: {:search_library, :controller, filter, _opts}
      }) do
    case typecycling_variant(filter) do
      nil -> MapSet.new([:cycling])
      variant -> MapSet.new([:cycling, {:typecycling, variant}])
    end
  end

  def ability_keywords(%{kind: :activated, cycling?: true}), do: MapSet.new([:cycling])
  def ability_keywords(%{kind: :triggered, echo?: true}), do: MapSet.new([:echo])

  def ability_keywords(%{kind: :triggered, cumulative_upkeep?: true}),
    do: MapSet.new([:cumulative_upkeep])

  def ability_keywords(%{kind: :activated, unearth?: true}), do: MapSet.new([:unearth])
  def ability_keywords(%{kind: :activated, encore?: true}), do: MapSet.new([:encore])
  def ability_keywords(%{kind: :activated, ninjutsu?: true}), do: MapSet.new([:ninjutsu])
  def ability_keywords(%{kind: :activated, station?: true}), do: MapSet.new([:station])
  def ability_keywords(%{kind: :kicker}), do: MapSet.new([:kicker])
  def ability_keywords(%{kind: :flashback}), do: MapSet.new([:flashback])
  def ability_keywords(%{kind: :bestow}), do: MapSet.new([:bestow])
  def ability_keywords(%{kind: :buyback}), do: MapSet.new([:buyback])
  def ability_keywords(%{kind: :dash}), do: MapSet.new([:dash])
  def ability_keywords(%{kind: :morph, megamorph?: true}), do: MapSet.new([:megamorph])
  def ability_keywords(%{kind: :morph}), do: MapSet.new([:morph])
  def ability_keywords(%{kind: :disguise}), do: MapSet.new([:disguise])
  def ability_keywords(%{kind: :madness}), do: MapSet.new([:madness])
  def ability_keywords(%{kind: :suspend}), do: MapSet.new([:suspend])
  def ability_keywords(%{kind: :foretell}), do: MapSet.new([:foretell])
  def ability_keywords(%{kind: :plot}), do: MapSet.new([:plot])

  def ability_keywords(%{kind: :cost_reduction, affinity?: true}),
    do: MapSet.new([:affinity])

  def ability_keywords(_), do: MapSet.new()

  defp typecycling_variant({:and, [:card, {:supertype, :basic}, {:type, :land}]}),
    do: "basic land"

  defp typecycling_variant({:and, [:card, {:type, card_type}]}) when is_atom(card_type),
    do: Atom.to_string(card_type)

  defp typecycling_variant({:and, [:card, {:subtype, subtype}]}) when is_binary(subtype),
    do: String.downcase(subtype)

  defp typecycling_variant(_), do: nil

  # CR 202.3e / CR 107.3g: {X} in a spell's mana cost equals the chosen X while on `:stack`,
  # and 0 in every other zone.
  defp effective_mana_value(%GameObject{zone: :stack, stack_data: %{x_value: x}}, base)
       when is_integer(x) and x >= 0 do
    ManaCost.mana_value(base.mana_cost, x_value: x)
  end

  defp effective_mana_value(_obj, base), do: base.mana_value
end
