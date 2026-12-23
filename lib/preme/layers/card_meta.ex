defmodule Preme.Layers.CardMeta do
  @moduledoc """
  Process-local, reference-validated cache of derived printed metadata for
  `%Preme.CardDefinition{}` structs.

  Used by `Preme.Layers.Base`, `Preme.Layers.ObjectCache`, `Preme.Layers`, and
  `Preme.Triggers.StateTriggers` to avoid recomputing base keywords, changeling and
  devoid CDAs, synthesized keyword triggers, CR 305.6 intrinsic land abilities, P/T
  normalization, pre-built `%Preme.Characteristics{}` templates, and static/trigger
  fast-path flags for unmodified card definitions.

  ## Cache keying and soundness

  Entries are stored in the process dictionary under `:preme_layers_card_meta_cache`
  (resetting on overflow past 512 keys). Single-face definitions key on `oracle_id`
  (or `{:anon, name, layout}` when empty); multi-face definitions key on
  `{base_key, zone_kind, active_face}` so face-dependent layouts never collide.

  Every lookup validates the caller's `%CardDefinition{}` via `Preme.TermIdentity.same?/2`
  across three progressively general slot forms—a single exact pointer, up to 32
  structurally equal references sharing one metadata map, and up to 4 structurally
  distinct variants per key—so copy exceptions, synthetic cards, and mutated definitions
  can never observe stale metadata.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.Layers.Base
  alias Preme.Predicate.Match
  alias Preme.TermIdentity
  alias Preme.Zones

  @cache_key :preme_layers_card_meta_cache
  @max_entries 512
  @max_refs 32
  @max_variants 4
  @all_zone_kinds [:battlefield, :hand, :graveyard, :exile, :stack, :library, :command]

  # Every field of `%Preme.Characteristics{}` populated by `build_meta/2` templates.
  # Verified against `Preme.Characteristics.__struct__/0` by `engine_cache_ratchets_test.exs`.
  @template_characteristics_fields [
    :name,
    :names,
    :mana_cost,
    :mana_value,
    :supertypes,
    :types,
    :subtypes,
    :colors,
    :power,
    :toughness,
    :loyalty,
    :defense,
    :keywords,
    :abilities,
    :controller_id
  ]

  # Ratchet accessor verified by `test/preme/engine_cache_ratchets_test.exs`.
  @doc false
  def template_characteristics_fields, do: @template_characteristics_fields

  # Clears the process-local cache; invoked by `Preme.Layers.clear_caches/0`.
  @doc false
  def clear_cache do
    Process.delete(@cache_key)
    :ok
  end

  @typedoc """
  Derived printed metadata cached for a resolved `%Preme.CardDefinition{}` face.

  * `:eff_base` — effective `%Preme.CardDefinition{}` for the resolved face and zone.
  * `:split_names` — list of component names for split/combined faces, or `nil`.
  * `:keywords` — base keyword `MapSet` extracted from printed abilities.
  * `:subtypes` — printed subtypes with the CR 702.73a changeling CDA applied.
  * `:colors` — printed colors with the CR 702.114a devoid CDA applied.
  * `:base_abilities` — printed abilities plus synthesized keyword triggers.
  * `:intrinsic` — CR 305.6 intrinsic basic-land mana abilities.
  * `:full_abilities` — `:base_abilities ++ :intrinsic`.
  * `:norm_power`, `:norm_toughness` — printed P/T with dynamic `*` normalized.
  * `:bf_chars`, `:off_chars` — pre-built `%Preme.Characteristics{}` templates (with
    `controller_id: nil`) for counterless battlefield vs. off-battlefield objects.
  * `:static_zones` — `:none` or `MapSet` of zone kinds where any printed static ability
    (or `:unleash` on `:battlefield`) functions.
  * `:off_board_filter_zones` — `:none` or `MapSet` of zone kinds where an active static
    ability can match off-board objects or grant an ability that can.
  * `:has_layer2_static?` — `true` if printed abilities can apply or introduce a Layer 2
    control-changing effect.
  * `:has_state_trigger?` — `true` if printed abilities include or can introduce a
    `:state_trigger` ability.
  * `:has_library_trigger?` — `true` if any printed triggered ability functions in `:library`.
  """
  @type t :: %{
          eff_base: CardDefinition.t(),
          split_names: [String.t()] | nil,
          keywords: MapSet.t(term()),
          subtypes: [String.t()],
          colors: [atom()],
          base_abilities: [map()],
          intrinsic: [map()],
          full_abilities: [map()],
          norm_power: integer() | nil,
          norm_toughness: integer() | nil,
          bf_chars: Characteristics.t(),
          off_chars: Characteristics.t(),
          static_zones: :none | MapSet.t(atom()),
          off_board_filter_zones: :none | MapSet.t(atom()),
          has_layer2_static?: boolean(),
          has_state_trigger?: boolean(),
          has_library_trigger?: boolean()
        }

  @doc """
  Returns derived printed metadata for `raw_base` in `zone` with `active_face`,
  computing and caching it in the process dictionary on a miss.

  Single-face cards (`faces: []`) share one cache entry across all zones; multi-face
  cards resolve `Preme.CardDefinition.effective_base/3` per `{zone_kind, active_face}`.
  """
  @spec fetch(CardDefinition.t(), term(), pos_integer() | :both) :: t()
  def fetch(%CardDefinition{faces: []} = raw_base, _zone, _active_face) do
    fetch_cached(raw_base, base_cache_key(raw_base), :single)
  end

  def fetch(%CardDefinition{} = raw_base, zone, active_face) do
    # Key multi-face cards on `{base_key, zone_kind, active_face}` without hardcoding
    # layout-specific face rules so split, room, adventure, omen, transform, flip, and
    # meld cards never collide across face states.
    key = {base_cache_key(raw_base), Zones.zone_kind(zone), active_face}
    fetch_cached(raw_base, key, {:multi, zone, active_face})
  end

  # Three-state cache slots: `{ref, meta}` (single pointer), `{:refs, refs, canonical, meta}`
  # (equal structs sharing one `meta`), and `{:variants, entries, :v}` (distinct structs
  # sharing a key, e.g., copy exceptions or synthetic test cards).
  defp fetch_cached(raw_base, key, mode) do
    cache = Process.get(@cache_key) || %{}

    case Map.get(cache, key) do
      {cached_base, meta} ->
        if TermIdentity.same?(cached_base, raw_base),
          do: meta,
          else: resolve_single_miss(cache, key, cached_base, meta, raw_base, mode)

      {:refs, refs, canonical, meta} ->
        if any_same?(refs, raw_base),
          do: meta,
          else: resolve_refs_miss(cache, key, refs, canonical, meta, raw_base, mode)

      {:variants, variants, :v} ->
        resolve_variants(cache, key, variants, raw_base, mode)

      nil ->
        meta = compute_meta(raw_base, mode)
        put_cache(cache, key, {raw_base, meta})
        meta
    end
  end

  defp compute_meta(raw_base, :single), do: build_meta(raw_base, nil)

  defp compute_meta(raw_base, {:multi, zone, active_face}) do
    {eff_base, split_names} = CardDefinition.effective_base(raw_base, zone, active_face)
    build_meta(eff_base, split_names)
  end

  defp any_same?([], _target), do: false

  defp any_same?([ref | rest], target) do
    if TermIdentity.same?(ref, target), do: true, else: any_same?(rest, target)
  end

  defp resolve_single_miss(cache, key, cached_base, meta, raw_base, mode) do
    if cached_base == raw_base do
      put_cache(cache, key, {:refs, [raw_base, cached_base], cached_base, meta})
      meta
    else
      new_meta = compute_meta(raw_base, mode)

      put_cache(
        cache,
        key,
        {:variants, [{[raw_base], raw_base, new_meta}, {[cached_base], cached_base, meta}], :v}
      )

      new_meta
    end
  end

  defp resolve_refs_miss(cache, key, refs, canonical, meta, raw_base, mode) do
    if canonical == raw_base do
      if length(refs) < @max_refs do
        put_cache(cache, key, {:refs, [raw_base | refs], canonical, meta})
      end

      meta
    else
      new_meta = compute_meta(raw_base, mode)

      put_cache(
        cache,
        key,
        {:variants, [{[raw_base], raw_base, new_meta}, {refs, canonical, meta}], :v}
      )

      new_meta
    end
  end

  defp resolve_variants(cache, key, variants, raw_base, mode) do
    case find_variant_by_ref(variants, raw_base) do
      {:ok, meta} -> meta
      :miss -> resolve_variants_eq(cache, key, variants, raw_base, mode)
    end
  end

  defp resolve_variants_eq(cache, key, variants, raw_base, mode) do
    case find_variant_by_eq(variants, raw_base, []) do
      {:ok, meta, updated_variants} ->
        put_cache(cache, key, {:variants, updated_variants, :v})
        meta

      :miss ->
        new_meta = compute_meta(raw_base, mode)
        updated = [{[raw_base], raw_base, new_meta} | Enum.take(variants, @max_variants - 1)]
        put_cache(cache, key, {:variants, updated, :v})
        new_meta
    end
  end

  defp find_variant_by_ref([], _raw_base), do: :miss

  defp find_variant_by_ref([{refs, _canonical, meta} | rest], raw_base) do
    if any_same?(refs, raw_base) do
      {:ok, meta}
    else
      find_variant_by_ref(rest, raw_base)
    end
  end

  defp find_variant_by_eq([], _raw_base, _acc), do: :miss

  defp find_variant_by_eq([{refs, canonical, meta} | rest], raw_base, acc) do
    if canonical == raw_base do
      new_refs = if length(refs) < @max_refs, do: [raw_base | refs], else: refs
      {:ok, meta, Enum.reverse(acc, [{new_refs, canonical, meta} | rest])}
    else
      find_variant_by_eq(rest, raw_base, [{refs, canonical, meta} | acc])
    end
  end

  @doc "Returns `true` if `meta` has any printed static ability (or `:unleash`) active in `zone_kind`."
  @spec static_active_in_zone?(t(), atom()) :: boolean()
  def static_active_in_zone?(%{static_zones: :none}, _zone_kind), do: false

  def static_active_in_zone?(%{static_zones: zones}, zone_kind),
    do: MapSet.member?(zones, zone_kind)

  @doc """
  Returns `true` if `meta` has any static ability active in `zone_kind` whose filter can
  match off-board objects or whose modifications can introduce one.
  """
  @spec off_board_filter_in_zone?(t(), atom()) :: boolean()
  def off_board_filter_in_zone?(%{off_board_filter_zones: :none}, _zone_kind), do: false

  def off_board_filter_in_zone?(%{off_board_filter_zones: zones}, zone_kind),
    do: MapSet.member?(zones, zone_kind)

  defp base_cache_key(%CardDefinition{oracle_id: oid}) when is_binary(oid) and oid != "", do: oid
  defp base_cache_key(%CardDefinition{name: name, layout: layout}), do: {:anon, name, layout}

  defp put_cache(cache, key, value) do
    next =
      if map_size(cache) >= @max_entries do
        %{key => value}
      else
        Map.put(cache, key, value)
      end

    Process.put(@cache_key, next)
  end

  defp build_meta(%CardDefinition{} = base, split_names) do
    types = base.types
    abilities = base.abilities || []
    keywords = Base.extract_base_keywords(abilities)
    subtypes = Base.apply_changeling_cda(base.subtypes, types, keywords)
    colors = Base.apply_devoid_cda(base.colors, keywords)
    keyword_triggers = Characteristics.synthesize_keyword_triggers(abilities)
    base_abilities = abilities ++ keyword_triggers
    intrinsic = Characteristics.intrinsic_land_abilities(:battlefield, types, subtypes)
    full_abilities = base_abilities ++ intrinsic
    norm_power = Base.normalize_base_pt(base.power)
    norm_toughness = Base.normalize_base_pt(base.toughness)

    creature? = :creature in types
    planeswalker? = :planeswalker in types
    battle? = :battle in types

    {bf_power, bf_toughness} =
      if creature? do
        {norm_power || 0, norm_toughness || 0}
      else
        {nil, nil}
      end

    off_chars = %Characteristics{
      name: base.name,
      names: split_names,
      mana_cost: base.mana_cost,
      mana_value: base.mana_value,
      supertypes: base.supertypes,
      types: types,
      subtypes: subtypes,
      colors: colors,
      power: norm_power,
      toughness: norm_toughness,
      loyalty: if(planeswalker?, do: base.loyalty, else: nil),
      defense: if(battle?, do: base.defense, else: nil),
      keywords: keywords,
      abilities: full_abilities,
      controller_id: nil
    }

    bf_chars = %{
      off_chars
      | power: bf_power,
        toughness: bf_toughness,
        loyalty: if(planeswalker?, do: 0, else: nil),
        defense: if(battle?, do: 0, else: nil)
    }

    static_zones = compute_static_zones(abilities)
    off_board_filter_zones = compute_off_board_filter_zones(abilities, static_zones)

    %{
      eff_base: base,
      split_names: split_names,
      keywords: keywords,
      subtypes: subtypes,
      colors: colors,
      base_abilities: base_abilities,
      intrinsic: intrinsic,
      full_abilities: full_abilities,
      norm_power: norm_power,
      norm_toughness: norm_toughness,
      bf_chars: bf_chars,
      off_chars: off_chars,
      static_zones: static_zones,
      off_board_filter_zones: off_board_filter_zones,
      has_layer2_static?: abilities_have_layer2_static?(abilities),
      has_state_trigger?: abilities_have_state_trigger?(full_abilities),
      has_library_trigger?: abilities_have_library_trigger?(full_abilities, subtypes)
    }
  end

  defp compute_static_zones(abilities) do
    zones =
      Enum.reduce(@all_zone_kinds, [], fn zk, acc ->
        if Enum.any?(abilities, &ability_static_active_in_zone?(&1, zk)) do
          [zk | acc]
        else
          acc
        end
      end)

    case zones do
      [] -> :none
      list -> MapSet.new(list)
    end
  end

  defp ability_static_active_in_zone?(%{kind: :static} = ab, zone_kind) do
    Characteristics.functions_in_zone?(ab, zone_kind)
  end

  defp ability_static_active_in_zone?(%{kind: :static_group, statics: subs}, zone_kind)
       when is_list(subs) do
    Enum.any?(subs, &ability_static_active_in_zone?(&1, zone_kind))
  end

  # CR 702.98a: Unleash produces a `cant_block` rule effect in `Preme.Layers` when the
  # permanent has a +1/+1 counter, so it must opt out of the empty-RuleEffects fast path.
  defp ability_static_active_in_zone?(%{kind: :keyword, keywords: kws}, :battlefield)
       when is_list(kws) do
    :unleash in kws
  end

  defp ability_static_active_in_zone?(_, _zone_kind), do: false

  defp compute_off_board_filter_zones(_abilities, :none), do: :none

  defp compute_off_board_filter_zones(abilities, static_zones) do
    zones =
      Enum.reduce(static_zones, [], fn zk, acc ->
        if Enum.any?(abilities, &static_has_off_board_filter?(&1, zk)) do
          [zk | acc]
        else
          acc
        end
      end)

    case zones do
      [] -> :none
      list -> MapSet.new(list)
    end
  end

  defp static_has_off_board_filter?(%{kind: :static, filter: f} = ab, zk) do
    Characteristics.functions_in_zone?(ab, zk) and
      (filter_can_match_off_board?(f, true) or
         mods_grant_off_board_filter?(Map.get(ab, :modifications, [])))
  end

  defp static_has_off_board_filter?(%{kind: :static_group, statics: subs}, zk)
       when is_list(subs) do
    Enum.any?(subs, &static_has_off_board_filter?(&1, zk))
  end

  defp static_has_off_board_filter?(_, _), do: false

  # Returns `true` if `mods` can introduce an off-board-matching static ability (conservatively
  # `true` for any Layer 1 copy modification or a Layer 6 granted static with an off-board filter).
  # Used by `Preme.Layers` when inspecting floating continuous effects.
  @doc false
  def mods_grant_off_board_filter?(mods) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer1, _} -> true
      {:layer6, {:grant_ability, inner_ab}} -> granted_ability_has_off_board_filter?(inner_ab)
      _ -> false
    end)
  end

  def mods_grant_off_board_filter?(_), do: false

  defp granted_ability_has_off_board_filter?(%{kind: :static, filter: f} = ab) do
    filter_can_match_off_board?(f, true) or
      mods_grant_off_board_filter?(Map.get(ab, :modifications, []))
  end

  defp granted_ability_has_off_board_filter?(%{kind: :static_group, statics: subs})
       when is_list(subs) do
    Enum.any?(subs, &granted_ability_has_off_board_filter?/1)
  end

  defp granted_ability_has_off_board_filter?(_), do: false

  # Returns `true` when `filter` is not provably restricted to active zones (battlefield,
  # stack, or players). When `self_restricted?` is `true`, `:self` is treated as already
  # covered because any off-board object with an active static ability is tracked separately
  # in `ObjectCache`'s `off_board_active_oids`; floating effects pass `false`.
  @doc false
  def filter_can_match_off_board?(nil, _self_restricted?), do: false
  def filter_can_match_off_board?({:player, _}, _self_restricted?), do: false

  def filter_can_match_off_board?(filter, self_restricted?) do
    not filter_restricted_to_active_zones?(Match.normalize(filter), self_restricted?)
  end

  defp filter_restricted_to_active_zones?(pred, _self_restricted?)
       when pred in [
              :permanent,
              :spell,
              :cast_spell,
              :cast_from_own_hand,
              :stack_object,
              :attached,
              :attacking,
              :attacking_or_blocking,
              :player,
              :opponent
            ],
       do: true

  defp filter_restricted_to_active_zones?({:first_spell_cast_this_turn, _}, _self_restricted?),
    do: true

  defp filter_restricted_to_active_zones?(:self, true), do: true

  defp filter_restricted_to_active_zones?({:and, preds}, self_restricted?)
       when is_list(preds) do
    not List.improper?(preds) and
      Enum.any?(preds, &filter_restricted_to_active_zones?(&1, self_restricted?))
  end

  defp filter_restricted_to_active_zones?({:or, preds}, self_restricted?)
       when is_list(preds) do
    not List.improper?(preds) and
      Enum.all?(preds, &filter_restricted_to_active_zones?(&1, self_restricted?))
  end

  defp filter_restricted_to_active_zones?(_pred, _self_restricted?), do: false

  defp abilities_have_layer2_static?(abilities) do
    Enum.any?(abilities, &ability_has_layer2_static?/1)
  end

  # Recursively checks whether a static ability or static group can apply or introduce a
  # Layer 2 control-changing effect.
  @doc false
  def ability_has_layer2_static?(%{kind: :static, modifications: mods}) when is_list(mods) do
    mods_have_layer2?(mods)
  end

  def ability_has_layer2_static?(%{kind: :static_group, statics: subs}) when is_list(subs) do
    Enum.any?(subs, &ability_has_layer2_static?/1)
  end

  def ability_has_layer2_static?(_), do: false

  # Returns `true` if `mods` contains a Layer 2 modification, a Layer 1 copy modification
  # (which could copy a Layer 2 static), or a Layer 6 granted Layer 2 static. Used by
  # `Preme.Layers.has_layer2_effects?/1`.
  @doc false
  def mods_have_layer2?(mods) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer1, _} -> true
      {:layer2, _} -> true
      {:layer6, {:grant_ability, inner}} -> ability_has_layer2_static?(inner)
      _ -> false
    end)
  end

  def mods_have_layer2?(_), do: false

  defp abilities_have_state_trigger?(abilities) do
    Enum.any?(abilities, &ability_has_state_trigger?/1)
  end

  # Checks whether an ability is or can introduce a `:state_trigger` triggered ability.
  @doc false
  def ability_has_state_trigger?(%{kind: :triggered, event: :state_trigger}), do: true

  def ability_has_state_trigger?(%{kind: :static, modifications: mods}) when is_list(mods) do
    mods_have_state_trigger?(mods)
  end

  def ability_has_state_trigger?(%{kind: :static_group, statics: subs}) when is_list(subs) do
    Enum.any?(subs, &ability_has_state_trigger?/1)
  end

  def ability_has_state_trigger?(_), do: false

  # Returns `true` if `mods` could introduce a state-triggered ability via Layer 1 copy,
  # Layer 6 keyword grant, or Layer 6 granted ability. Used by `Preme.Triggers.StateTriggers`.
  @doc false
  def mods_have_state_trigger?(mods) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer1, _} -> true
      {:layer6, {:grant_keyword, _}} -> true
      {:layer6, {:grant_ability, inner}} -> ability_has_state_trigger?(inner)
      _ -> false
    end)
  end

  def mods_have_state_trigger?(_), do: false

  defp abilities_have_library_trigger?(abilities, subtypes) do
    Enum.any?(abilities, fn
      %{kind: :triggered} = ab ->
        Characteristics.functions_in_zone?(ab, :library, subtypes: subtypes)

      _ ->
        false
    end)
  end
end
