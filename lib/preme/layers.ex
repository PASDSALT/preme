defmodule Preme.Layers do
  @moduledoc """
  CR 613 Continuous Effect Layer Pipeline (Batch 4: Layer 6, Layer 7c, and
  post-layer CR 613.11 RuleEffects; pass-through seams preserved for Layers 1–5
  and 7a/7b/7d).

  Ported and adapted from `Pie.Layers` (D16 / D18 — zero `{:mfa, _}` hooks):
    * **CR 613.6 multi-layer lock-in (avoiding PIE finding #2):** Effects record
      their matched `affected_object_ids` in `started` in the earliest layer they
      enter; subsequent layers reuse that locked set without re-evaluating
      `filter` or `condition`.
    * **CR 613.4c / CR 613.7c P/T counters (avoiding PIE findings #4 & #5):**
      General `±X/±Y` counters on creatures (and creature cards in non-battlefield
      zones per CR 122.1a) participate directly in Layer 7c with per-kind
      `counter_timestamps`, gated strictly on `:creature in entry.types` and
      integer `power`/`toughness`.
    * **CR 107.1b negative P/T:** Power and toughness are never clamped to 0.
    * **O(1) fast path:** When `state.continuous_effects == []` and no active
      object carries a `:static` ability, bypasses layer evaluation completely.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.ContinuousEffect
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers.Base
  alias Preme.Layers.Dependency
  alias Preme.LKI

  use Preme.Templates.ClauseRecorder, functions: [:apply_single_mod, :apply_player_rule_mod]
  alias Preme.Predicate.Match
  alias Preme.RuleEffects
  alias Preme.Subtypes
  alias Preme.Templates.CreatureTypes
  alias Preme.Zones

  # CR 613.1–613.4: Layer 1 has no effects in Foundations (an object's starting values
  # are its copiable values, `obj.base`; see `copiable_values/2`); 7d stays a seam.
  @layers [:layer2, :layer3, :layer4, :layer5, :layer6, :layer7a, :layer7b, :layer7c]

  @type snapshot :: %{
          chars: %{optional(GameObject.object_id()) => Characteristics.t()},
          rules: RuleEffects.t()
        }

  @doc """
  Evaluates all live objects in `state` and CR 613.11 `RuleEffects` in a single pass.
  """
  @spec evaluate_snapshot(GameState.t()) :: snapshot()
  def evaluate_snapshot(%GameState{} = state) do
    if fast_path?(state) do
      %{chars: fast_characteristics_map(state.objects), rules: RuleEffects.empty()}
    else
      active_ids = collect_active_object_ids(state)
      {working, started} = run_layers(state, @layers, active_ids)
      chars = build_characteristics_map(state.objects, working)
      rules = evaluate_rule_effects(state, working, started)
      %{chars: chars, rules: rules}
    end
  end

  @doc """
  Evaluates all live objects in `state`, returning `%{object_id => %Characteristics{}}`.
  """
  @spec evaluate_all(GameState.t()) :: %{optional(GameObject.object_id()) => Characteristics.t()}
  def evaluate_all(%GameState{} = state) do
    if fast_path?(state) do
      fast_characteristics_map(state.objects)
    else
      active_ids = collect_active_object_ids(state)
      {working, _started} = run_layers(state, @layers, active_ids)
      build_characteristics_map(state.objects, working)
    end
  end

  defp fast_characteristics_map(objects) do
    Map.new(objects, fn {oid, obj} -> {oid, fast_characteristics(obj)} end)
  end

  defp build_characteristics_map(objects, working) do
    Map.new(objects, fn {oid, obj} ->
      {oid, working_or_fast_characteristics(working, oid, obj)}
    end)
  end

  defp working_or_fast_characteristics(working, oid, obj) do
    case Map.fetch(working, oid) do
      {:ok, entry} -> Base.entry_to_characteristics(entry)
      :error -> fast_characteristics(obj)
    end
  end

  @doc """
  Evaluates effective characteristics for a single `object_id`.
  """
  @spec evaluate_object(GameState.t(), GameObject.object_id()) :: Characteristics.t()
  def evaluate_object(%GameState{} = state, object_id) do
    obj = Map.fetch!(state.objects, object_id)

    if fast_path?(state) do
      fast_characteristics(obj)
    else
      evaluate_object_non_fast(state, object_id, obj)
    end
  end

  defp evaluate_object_non_fast(state, object_id, obj) do
    active_ids = collect_active_object_ids(state)

    if MapSet.member?(active_ids, object_id) do
      {working, _started} = run_layers(state, @layers, active_ids)
      working |> Map.fetch!(object_id) |> Base.entry_to_characteristics()
    else
      fast_characteristics(obj)
    end
  end

  @doc """
  Evaluates CR 613.11 rule effects (`:cant_attack`, `:cant_block`).
  """
  @spec rule_effects(GameState.t()) :: RuleEffects.t()
  def rule_effects(%GameState{} = state) do
    if fast_path?(state) do
      RuleEffects.empty()
    else
      evaluate_snapshot(state).rules
    end
  end

  @all_colors [:white, :blue, :black, :red, :green]
  defdelegate apply_bestow_characteristics(chars), to: Base
  defdelegate fast_characteristics(obj), to: Base
  defdelegate ability_keywords(ability), to: Base
  # --- Fast Path Check ---

  @doc false
  # True when no continuous effect or static ability exists, so characteristics are
  # exactly the printed values (used by the control reconciler to skip evaluation).
  @spec fast_path_state?(GameState.t()) :: boolean()
  def fast_path_state?(%GameState{} = state), do: fast_path?(state)

  defp fast_path?(%GameState{continuous_effects: [_ | _]}), do: false

  defp fast_path?(%GameState{} = state) do
    not Enum.any?(state.objects, fn {_oid,
                                     %GameObject{
                                       zone: zone,
                                       bestowed?: bestowed?,
                                       face_down?: face_down?,
                                       active_face: active_face
                                     } = obj} ->
      not face_down? and
        (bestowed? or
           (
             zone_kind = Zones.zone_kind(zone)

             case GameObject.effective_copy_base(obj) do
               %CardDefinition{} = base ->
                 {eff_base, _} = CardDefinition.effective_base(base, zone, active_face)
                 Enum.any?(eff_base.abilities, &static_active_in_zone?(&1, zone_kind))

               _ ->
                 false
             end
           ))
    end)
  end

  defp static_active_in_zone?(%{kind: :static} = ab, zone_kind) do
    Characteristics.functions_in_zone?(ab, zone_kind)
  end

  defp static_active_in_zone?(%{kind: :static_group, statics: subs}, zone_kind)
       when is_list(subs) do
    Enum.any?(subs, &static_active_in_zone?(&1, zone_kind))
  end

  # CR 702.98a: Unleash enforces a static blocking restriction while the permanent has a
  # +1/+1 counter on it, so any battlefield permanent with printed :unleash must bypass fast_path?.
  defp static_active_in_zone?(%{kind: :keyword, keywords: kws}, :battlefield)
       when is_list(kws) do
    :unleash in kws
  end

  defp static_active_in_zone?(_, _zone_kind), do: false

  # --- Active Object Collection ---

  defp collect_active_object_ids(%GameState{} = state) do
    bf_ids = Zones.ids(state, :battlefield)
    stack_ids = Zones.ids(state, :stack)
    cmd_ids = Zones.ids(state, :command)

    ce_ids =
      Enum.flat_map(state.continuous_effects, fn
        %ContinuousEffect{affected_object_ids: %MapSet{} = oids} -> MapSet.to_list(oids)
        _ -> []
      end)

    # CR 122.1a / PIE finding #5: Include off-battlefield :card objects carrying
    # counters so their ±X/±Y counters always evaluate inside Layer 7c.
    off_board_counter_ids =
      for {oid, %GameObject{zone: zone, kind: :card, face_down?: face_down?, counters: counters}} <-
            state.objects,
          zone not in [:battlefield, :stack, :command],
          not (zone == :exile and face_down?),
          is_map(counters) and map_size(counters) > 0 do
        oid
      end

    # CR 604.3 / CR 113.6: Include off-battlefield objects with static abilities that
    # function in their current zone (such as Layer 7a P/T CDAs).
    off_board_static_ids =
      for {oid,
           %GameObject{
             zone: zone,
             face_down?: face_down?,
             active_face: active_face,
             base: %CardDefinition{} = base
           }} <-
            state.objects,
          zone not in [:battlefield, :stack, :command],
          not (zone == :exile and face_down?),
          {eff_base, _} = CardDefinition.effective_base(base, zone, active_face),
          is_list(eff_base.abilities),
          zone_kind = Zones.zone_kind(zone),
          Enum.any?(eff_base.abilities, &static_active_in_zone?(&1, zone_kind)) do
        oid
      end

    # D16 single read path: If any active filter-based effect can target off-battlefield
    # objects (e.g. `{:in_zone, :graveyard}` / `:exile`), include all objects in those zones
    # so `evaluate_all/1`, `evaluate_snapshot/1`, and `evaluate_object/2` always agree.
    off_board_filter_ids =
      if any_off_board_filter_effect?(state) do
        Map.keys(state.objects)
      else
        []
      end

    (bf_ids ++
       stack_ids ++
       cmd_ids ++ ce_ids ++ off_board_counter_ids ++ off_board_static_ids ++ off_board_filter_ids)
    |> Enum.filter(&Map.has_key?(state.objects, &1))
    |> MapSet.new()
  end

  defp any_off_board_filter_effect?(%GameState{} = state) do
    floating? = Enum.any?(state.continuous_effects, &floating_has_off_board_filter?/1)

    floating? or
      Enum.any?(state.objects, fn {_oid,
                                   %GameObject{
                                     zone: zone,
                                     face_down?: face_down?,
                                     active_face: active_face
                                   } = obj} ->
        not face_down? and
          case GameObject.effective_copy_base(obj) do
            %CardDefinition{} = base ->
              {eff_base, _} = CardDefinition.effective_base(base, zone, active_face)
              object_has_off_board_filter?(eff_base, Zones.zone_kind(zone))

            _ ->
              false
          end
      end)
  end

  defp floating_has_off_board_filter?(%ContinuousEffect{unclaimed_next_spell_filter: f})
       when not is_nil(f),
       do: false

  defp floating_has_off_board_filter?(%ContinuousEffect{
         affected_object_ids: oids,
         filter: f,
         modifications: mods
       }) do
    (is_nil(oids) and filter_can_match_off_board?(f, false)) or
      mods_grant_off_board_filter?(mods)
  end

  defp object_has_off_board_filter?(%CardDefinition{abilities: abs}, zk) when is_list(abs) do
    Enum.any?(abs, &static_has_off_board_filter?(&1, zk))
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

  defp mods_grant_off_board_filter?(mods) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer6, {:grant_ability, inner_ab}} -> granted_ability_has_off_board_filter?(inner_ab)
      _ -> false
    end)
  end

  defp mods_grant_off_board_filter?(_), do: false

  defp granted_ability_has_off_board_filter?(%{kind: :static, filter: f} = ab) do
    filter_can_match_off_board?(f, true) or
      mods_grant_off_board_filter?(Map.get(ab, :modifications, []))
  end

  defp granted_ability_has_off_board_filter?(%{kind: :static_group, statics: subs})
       when is_list(subs) do
    Enum.any?(subs, &granted_ability_has_off_board_filter?/1)
  end

  defp granted_ability_has_off_board_filter?(_), do: false

  defp filter_can_match_off_board?(nil, _self_restricted?), do: false
  defp filter_can_match_off_board?({:player, _}, _self_restricted?), do: false

  defp filter_can_match_off_board?(filter, self_restricted?) do
    not filter_restricted_to_active_zones?(Match.normalize(filter), self_restricted?)
  end

  # True when `norm_filter` can only match objects already collected in `active_ids`
  # (:battlefield, :stack, :command, :attached, or :self when the source is active)
  # or no objects at all (:player / :opponent).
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

  # --- Layer Execution ---

  defp run_layers(state, layer_list, active_ids) do
    initial =
      Map.new(active_ids, fn oid ->
        {oid, Base.initial_working_entry(Map.fetch!(state.objects, oid))}
      end)

    Enum.reduce(layer_list, {initial, %{}}, fn layer, {working, started} ->
      run_single_layer(state, layer, working, started)
    end)
  end

  defp run_single_layer(state, :layer4, working, started) do
    effects = collect_layer_effects(state, :layer4, working, started)
    {next_working, next_started} = apply_effect_group(state, :layer4, effects, working, started)

    refreshed =
      Map.new(next_working, fn {oid, entry} ->
        obj = Map.fetch!(state.objects, oid)

        raw_base = GameObject.effective_copy_base(obj)

        {base_loyalty, base_defense} =
          if obj.face_down? or is_nil(raw_base) do
            {nil, nil}
          else
            {eff_base, _} = CardDefinition.effective_base(raw_base, obj.zone, obj.active_face)
            {eff_base.loyalty, eff_base.defense}
          end

        updated =
          entry
          |> refresh_intrinsic()
          |> Map.put(:loyalty, Base.effective_loyalty(obj, entry.types, base_loyalty))
          |> Map.put(:defense, Base.effective_defense(obj, entry.types, base_defense))
          |> Base.clear_noncreature_permanent_pt()

        {oid, updated}
      end)

    {refreshed, next_started}
  end

  defp run_single_layer(state, :layer5, working, started) do
    # CR 702.114a / CR 613.3: Devoid is a Layer 5 CDA that applies before non-CDA
    # color-changing effects in Layer 5 (and before Layer 6 ability removal).
    cda_working =
      Map.new(working, fn {oid, entry} ->
        {oid, %{entry | colors: Base.apply_devoid_cda(entry.colors, entry.keywords)}}
      end)

    effects = collect_layer_effects(state, :layer5, cda_working, started)
    apply_effect_group(state, :layer5, effects, cda_working, started)
  end

  defp run_single_layer(state, :layer6, working, started) do
    # CR 613.1f / CR 122.1b / CR 613.8a: Collect Layer 6 effects plus keyword-counter
    # effects, and re-collect if a Layer 6 grant adds a new static ability with Layer 6 mods.
    run_layer6_loop(state, working, started, %{})
  end

  defp run_single_layer(state, :layer7c, working, started) do
    base_effects = collect_layer_effects(state, :layer7c, working, started)
    counter_effects = collect_pt_counter_effects(state, working)
    all_effects = base_effects ++ counter_effects
    apply_effect_group(state, :layer7c, all_effects, working, started)
  end

  defp run_single_layer(state, layer, working, started) do
    effects = collect_layer_effects(state, layer, working, started)
    apply_effect_group(state, layer, effects, working, started)
  end

  defp run_layer6_loop(state, working, started, applied_keys) do
    base_effects = collect_layer_effects(state, :layer6, working, started)
    kw_counter_effects = collect_keyword_counter_effects(state, working)

    remaining =
      (base_effects ++ kw_counter_effects)
      |> Enum.reject(&Map.has_key?(applied_keys, &1.key))

    cond do
      remaining == [] ->
        {working, started}

      not Enum.any?(remaining, &grants_layer6_static?/1) ->
        apply_effect_group(state, :layer6, remaining, working, started)

      true ->
        chosen = Dependency.next(evaluator(state, :layer6), :layer6, remaining, working, started)

        {next_working, next_started} = apply_one_effect(state, :layer6, chosen, working, started)

        run_layer6_loop(
          state,
          next_working,
          next_started,
          Map.put(applied_keys, chosen.key, true)
        )
    end
  end

  defp grants_layer6_static?(%{modifications: mods}) when is_list(mods) do
    Enum.any?(mods, fn
      {:layer6, {:grant_ability, %{kind: :static, modifications: inner}}} ->
        has_layer_mod?(inner, :layer6)

      {:layer6, {:grant_ability, %{kind: :static_group, statics: subs}}} when is_list(subs) ->
        Enum.any?(subs, &has_layer_mod?(Map.get(&1, :modifications, []), :layer6))

      _ ->
        false
    end)
  end

  defp grants_layer6_static?(_), do: false

  # CR 122.1b: Keyword counters on permanents grant their keyword in Layer 6 at the
  # counter's timestamp (so later lose-all-abilities removes them and later counters survive).
  defp collect_keyword_counter_effects(state, working) do
    working
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {oid, entry} ->
      collect_object_keyword_counters(Map.get(state.objects, oid), oid, entry)
    end)
  end

  defp collect_object_keyword_counters(
         %GameObject{zone: zone, kind: kind, face_down?: face_down?, counters: counters} = obj,
         oid,
         entry
       )
       when (zone == :battlefield or (kind == :card and not (zone == :exile and face_down?))) and
              is_map(counters) and map_size(counters) > 0 do
    counters
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.with_index()
    |> Enum.flat_map(&keyword_counter_effect_entry(&1, obj, oid, entry))
  end

  defp collect_object_keyword_counters(_obj, _oid, _entry), do: []

  defp keyword_counter_effect_entry({{ckind, count}, idx}, obj, oid, entry) do
    case Base.parse_keyword_counter(ckind) do
      {:ok, kw} when is_integer(count) and count > 0 ->
        ts = Map.get(obj.counter_timestamps || %{}, ckind, obj.timestamp)
        reps = Base.keyword_counter_multiplicity(kw, count)

        [
          %{
            key: {:kw_counter, oid, ckind},
            kind: :kw_counter,
            source_object_id: oid,
            source_entity_id: obj.entity_id,
            ability_id: ckind,
            ability_index: {:kw_counter, idx},
            controller_id: entry.controller_id,
            timestamp: ts,
            filter: nil,
            condition: nil,
            affected_object_ids: MapSet.new([oid]),
            modifications: List.duplicate({:layer6, {:grant_keyword, kw}}, reps),
            line: nil
          }
        ]

      _ ->
        []
    end
  end

  defp apply_effect_group(state, layer, effects, working, started) do
    Dependency.apply_group(evaluator(state, layer), layer, effects, working, started)
  end

  defp evaluator(state, layer) do
    %{
      apply: &apply_one_effect(state, layer, &1, &2, &3),
      snapshot: &effect_snapshot(state, layer, &1, &2, &3)
    }
  end

  # CR 613.8a(b): A snapshot of what an effect would do now (its existence, what it
  # applies to, its resolved modifications, and for Layer 4 its effective per-target
  # subtype/basic-land deltas), compared before and after applying another effect.
  defp effect_snapshot(state, layer, working, started, eff) do
    cond do
      not Map.has_key?(started, eff.key) and not effect_present?(eff, working) ->
        {:gone}

      Map.has_key?(started, eff.key) ->
        matched = Map.fetch!(started, eff.key).affected_object_ids
        mods = resolve_mods(mods_for_layer(eff.modifications, layer), eff, working, state)
        alive_effect_snapshot(layer, mods, matched, working)

      condition_met?(state, working, eff) ->
        matched = resolve_effect_targets(state, working, started, eff)
        mods = resolve_mods(mods_for_layer(eff.modifications, layer), eff, working, state)
        alive_effect_snapshot(layer, mods, matched, working)

      true ->
        {:condition_false}
    end
  end

  defp alive_effect_snapshot(:layer4, mods, matched, working) do
    {:alive, mods, matched, layer4_target_deltas(mods, matched, working)}
  end

  defp alive_effect_snapshot(_layer, mods, matched, _working) do
    {:alive, mods, matched}
  end

  # CR 613.8a(b) / CR 205.3d / CR 305.7: Captures what Layer 4 type-changing mods
  # effectively do to each matched target (which proposed subtypes survive CR 205.3d
  # correlation pruning, whether all-creature-types applies, and whether CR 305.7
  # basic-land-type ability removal triggers).
  defp layer4_target_deltas(mods, matched, working) do
    Map.new(matched, fn oid ->
      case Map.fetch(working, oid) do
        {:ok, entry} -> {oid, layer4_entry_delta(entry, mods)}
        :error -> {oid, nil}
      end
    end)
  end

  defp layer4_entry_delta(entry, mods) do
    {_final_types, mod_deltas} =
      Enum.reduce(mods, {entry.types, []}, fn
        {:layer4, {:type_change, spec}}, {cur_types, acc} ->
          next_types = apply_card_type_change(cur_types, Map.get(spec, :card_types, :keep))
          subtype_spec = Map.get(spec, :subtypes, :keep)

          surviving =
            subtype_spec |> proposed_subtypes() |> Subtypes.prune_uncorrelated(next_types)

          all_ct? =
            Map.get(spec, :all_creature_types?, false) and
              Subtypes.correlated?(:creature, next_types)

          basic_land? = sets_basic_land_type?(subtype_spec, next_types)
          {next_types, [{surviving, all_ct?, basic_land?} | acc]}

        _other, acc_pair ->
          acc_pair
      end)

    Enum.reverse(mod_deltas)
  end

  defp proposed_subtypes({mode, sts}) when mode in [:add, :set] and is_list(sts), do: sts
  defp proposed_subtypes(_), do: []

  # --- Effect Collection ---

  defp collect_layer_effects(state, layer, working, started) do
    static_effects = collect_static_effects(state, layer, working, started)
    carryovers = collect_carryover_effects(layer, working, started, static_effects)
    floating = collect_floating_effects(state, layer, started)
    static_effects ++ carryovers ++ floating
  end

  defp collect_static_effects(state, layer, working, started) do
    working
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {oid, entry} ->
      obj = Map.fetch!(state.objects, oid)

      ctx = %{
        oid: oid,
        entry: entry,
        obj: obj,
        zone_kind: Zones.zone_kind(obj.zone),
        layer: layer,
        started: started
      }

      entry.abilities
      |> Enum.with_index()
      |> Enum.flat_map(&collect_ability_static_effects(&1, ctx))
    end)
  end

  defp collect_ability_static_effects({%{kind: :static} = ab, idx}, ctx) do
    ctx
    |> build_static_effect_entries(ab, {idx, 0}, nil)
    |> Enum.map(&Map.put(&1, :presence_id, Map.get(ab, :id)))
  end

  defp collect_ability_static_effects(
         {%{kind: :static_group, statics: sub_statics} = ab, idx},
         ctx
       )
       when is_list(sub_statics) do
    sub_statics
    |> Enum.with_index()
    |> Enum.flat_map(fn {sub, sub_idx} ->
      ctx
      |> build_static_effect_entries(sub, {idx, sub_idx}, {ab.id, sub_idx})
      |> Enum.map(&Map.put(&1, :presence_id, ab.id))
    end)
  end

  defp collect_ability_static_effects({%{kind: :dash} = ab, idx}, %{
         oid: oid,
         entry: entry,
         obj: %GameObject{zone: :battlefield, meta: %{dashed?: true}} = obj,
         layer: :layer6,
         started: started
       }) do
    # CR 702.109a / CR 613.8a: Dash's haste is a Layer 6 static ability on the permanent
    # so DependencySolver removes it when an ability-removing effect applies in Layer 6.
    ab_id = Map.get(ab, :id)
    key = {:static, oid, ab_id}

    if Map.has_key?(started, key) do
      []
    else
      [
        %{
          key: key,
          kind: :static,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          ability_id: ab_id,
          ability_index: {idx, 0},
          line: Map.get(ab, :line, 1),
          controller_id: entry.controller_id,
          timestamp: max(obj.timestamp, Map.get(ab, :granted_timestamp, 0)),
          filter: :self,
          condition: nil,
          affected_object_ids: nil,
          modifications: [{:layer6, {:grant_keyword, :haste}}],
          presence_id: ab_id
        }
      ]
    end
  end

  defp collect_ability_static_effects(_ability_with_idx, _ctx), do: []

  defp build_static_effect_entries(ctx, ab, idx, sub_key) do
    %{oid: oid, entry: entry, obj: obj, zone_kind: zone_kind, layer: layer, started: started} =
      ctx

    ab_id = Map.get(ab, :id)
    key = if sub_key, do: {:static, oid, sub_key}, else: {:static, oid, ab_id}

    if Characteristics.functions_in_zone?(ab, zone_kind) and
         has_layer_mod?(ab.modifications, layer) and
         not Map.has_key?(started, key) do
      [
        %{
          key: key,
          kind: :static,
          source_object_id: oid,
          source_entity_id: obj.entity_id,
          ability_id: ab_id || sub_key,
          ability_index: idx,
          line: Map.get(ab, :line, 1),
          controller_id: entry.controller_id,
          # CR 613.7a: A static ability granted by an effect has the granting effect's timestamp
          # if later than the object's own timestamp.
          timestamp: max(obj.timestamp, Map.get(ab, :granted_timestamp, 0)),
          filter: ab.filter,
          condition: Map.get(ab, :condition),
          affected_object_ids: nil,
          modifications: ab.modifications
        }
      ]
    else
      []
    end
  end

  # CR 613.6 / PIE finding #2: Carry over locked affected_object_ids from earlier layers
  # without re-evaluating filter or condition. Empty matches stay locked to empty.
  defp collect_carryover_effects(layer, working, started, already_collected) do
    existing_keys = MapSet.new(already_collected, & &1.key)
    Enum.flat_map(started, &carryover_effect_entry(&1, layer, working, existing_keys))
  end

  defp carryover_effect_entry({{:floating, _}, _record}, _layer, _working, _existing_keys),
    do: []

  defp carryover_effect_entry({key, record}, layer, working, existing_keys) do
    if MapSet.size(record.affected_object_ids) > 0 and
         not MapSet.member?(existing_keys, key) and
         has_layer_mod?(record.modifications, layer) do
      [build_carryover_effect(key, record, working)]
    else
      []
    end
  end

  defp build_carryover_effect(key, record, working) do
    live_ctrl =
      case Map.get(working, record.source_object_id) do
        %{controller_id: ctrl} -> ctrl
        _ -> record.controller_id
      end

    %{
      key: key,
      kind: :carryover,
      source_object_id: record.source_object_id,
      source_entity_id: Map.get(record, :source_entity_id),
      ability_id: record.ability_id,
      ability_index: record.ability_index,
      line: Map.get(record, :line, 1),
      controller_id: live_ctrl,
      timestamp: record.timestamp,
      filter: record.filter,
      condition: nil,
      affected_object_ids: record.affected_object_ids,
      modifications: record.modifications
    }
  end

  defp collect_floating_effects(%GameState{continuous_effects: effects}, layer, started) do
    Enum.flat_map(effects, &floating_effect_entry(&1, layer, started))
  end

  defp floating_effect_entry(%ContinuousEffect{unclaimed_next_spell_filter: f}, _layer, _started)
       when not is_nil(f),
       do: []

  defp floating_effect_entry(%ContinuousEffect{} = eff, layer, started) do
    if has_layer_mod?(eff.modifications, layer) do
      key = {:floating, eff.id}
      {cond_expr, oids} = floating_condition_and_targets(started, key, eff)

      [
        %{
          key: key,
          kind: :floating,
          source_object_id: eff.source_object_id,
          source_entity_id: Map.get(eff, :source_entity_id),
          ability_id: eff.id,
          ability_index: 0,
          line: Map.get(eff, :source_line) || 1,
          controller_id: eff.controller_id,
          timestamp: eff.timestamp,
          filter: eff.filter,
          condition: cond_expr,
          affected_object_ids: oids,
          modifications: eff.modifications
        }
      ]
    else
      []
    end
  end

  defp floating_condition_and_targets(started, key, eff) do
    case Map.fetch(started, key) do
      {:ok, record} -> {nil, record.affected_object_ids}
      :error -> {eff.condition, eff.affected_object_ids}
    end
  end

  # CR 122.1a / CR 613.4c / CR 613.7c (avoiding PIE findings #4 & #5):
  # Each ±X/±Y counter kind on a creature (or creature card in another zone) is a
  # first-class Layer 7c effect carrying its counter timestamp.
  defp collect_pt_counter_effects(state, working) do
    working
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {oid, entry} ->
      collect_object_pt_counters(Map.fetch!(state.objects, oid), oid, entry)
    end)
  end

  defp collect_object_pt_counters(obj, oid, entry) do
    if counter_pt_eligible?(obj, entry) do
      obj.counters
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.flat_map(&pt_counter_effect_entry(&1, obj, oid, entry))
    else
      []
    end
  end

  defp pt_counter_effect_entry({kind, count}, obj, oid, entry) do
    case Characteristics.parse_pt_counter(kind) do
      {:ok, dp, dt} when is_integer(count) and count > 0 ->
        ts = Map.get(obj.counter_timestamps, kind, obj.timestamp)

        [
          %{
            key: {:pt_counter, oid, kind},
            kind: :pt_counter,
            source_object_id: oid,
            ability_id: kind,
            ability_index: 0,
            controller_id: entry.controller_id,
            timestamp: ts,
            filter: nil,
            condition: nil,
            affected_object_ids: MapSet.new([oid]),
            modifications: [{:layer7c, {:modify_pt, {dp * count, dt * count}}}]
          }
        ]

      _ ->
        []
    end
  end

  # --- Applying One Effect ---

  defp apply_one_effect(state, layer, eff, working, started) do
    if not Map.has_key?(started, eff.key) and not effect_present?(eff, working) do
      # CR 613.8a / CR 613.6: A static ability removed earlier in this layer (e.g. by a
      # "loses all abilities" effect it depends on) generates no effect.
      {working, started}
    else
      do_apply_one_effect(state, layer, eff, working, started)
    end
  end

  defp do_apply_one_effect(state, layer, eff, working, started) do
    {matched_oids, next_started} =
      case Map.fetch(started, eff.key) do
        {:ok, record} ->
          {record.affected_object_ids, started}

        :error ->
          cond_ok? = condition_met?(state, working, eff)

          matched =
            if cond_ok? do
              resolve_effect_targets(state, working, started, eff)
            else
              MapSet.new()
            end

          record = %{
            source_object_id: eff.source_object_id,
            source_entity_id: Map.get(eff, :source_entity_id),
            ability_id: eff.ability_id,
            ability_index: eff.ability_index,
            line: Map.get(eff, :line, 1),
            controller_id: eff.controller_id,
            timestamp: eff.timestamp,
            filter: eff.filter,
            condition_met?: cond_ok?,
            affected_object_ids: matched,
            modifications: eff.modifications
          }

          next_s =
            if eff.kind in [:pt_counter, :kw_counter] do
              started
            else
              Map.put(started, eff.key, record)
            end

          {matched, next_s}
      end

    layer_mods = resolve_mods(mods_for_layer(eff.modifications, layer), eff, working, state)

    next_working =
      Enum.reduce(matched_oids, working, fn oid, acc_w ->
        case Map.fetch(acc_w, oid) do
          {:ok, entry} ->
            Map.put(acc_w, oid, apply_mods_to_entry(entry, layer_mods, eff, state))

          :error ->
            acc_w
        end
      end)

    {next_working, next_started}
  end

  defp apply_mods_to_entry(entry, mods, eff, state) do
    mods
    |> Enum.with_index()
    |> Enum.reduce(entry, fn {mod, mod_idx}, acc ->
      apply_single_mod(mod, mod_idx, acc, eff, state)
    end)
  end

  defp apply_single_mod({:layer6, {:grant_keyword, kw}}, mod_idx, acc, eff, _state) do
    trig_id = {:granted_keyword_trigger, eff.key, mod_idx}
    line = Map.get(eff, :line, 1)
    from_oid = eff.source_object_id
    from_eid = Map.get(eff, :source_entity_id)
    omit_provenance? = omit_grant_provenance?(eff, acc.object_id)

    {trig_from, trig_from_opts} =
      granted_trigger_provenance(omit_provenance?, from_oid, from_eid, line)

    extra_trigs =
      Characteristics.synthesize_single_keyword_trigger(
        kw,
        trig_id,
        line,
        trig_from,
        trig_from_opts
      )

    granted_abilities =
      case extra_trigs do
        [] ->
          [
            %{
              id: {:granted_keyword, eff.key, mod_idx},
              kind: :keyword,
              keywords: [kw]
            }
            |> apply_grant_provenance(omit_provenance?, from_oid, from_eid, line)
          ]

        trigs ->
          Enum.map(trigs, &Map.put(&1, :granted?, true))
      end

    %{
      acc
      | keywords: MapSet.put(acc.keywords, kw),
        abilities: acc.abilities ++ granted_abilities
    }
  end

  # CR 613.1f / CR 702.16n: Static protection from quality list with Aura self-exemption
  # ("This effect doesn't remove {SELF}.").
  defp apply_single_mod(
         {:layer6, {:grant_protection, preds, :exempt_self}},
         mod_idx,
         acc,
         eff,
         state
       )
       when is_list(preds) do
    exempt_oid = eff.source_object_id

    preds
    |> Enum.with_index()
    |> Enum.reduce(acc, fn {pred, idx}, acc2 ->
      kw =
        if is_integer(exempt_oid),
          do: {:protection, pred, {:exempt, exempt_oid}},
          else: {:protection, pred}

      apply_single_mod({:layer6, {:grant_keyword, kw}}, {mod_idx, idx}, acc2, eff, state)
    end)
  end

  # CR 613.1f / CR 607.2d / CR 702.16n: Static protection from the source permanent's chosen
  # color (with optional Aura self-exemption). If no color was chosen, grants nothing.
  defp apply_single_mod(
         {:layer6, {:grant_protection_chosen_color, mode}},
         mod_idx,
         acc,
         eff,
         state
       )
       when mode in [:normal, :exempt_self] do
    case source_choice(state, eff.source_object_id, :color) do
      color when color in @all_colors ->
        kw =
          if mode == :exempt_self and is_integer(eff.source_object_id) do
            {:protection, {:color, color}, {:exempt, eff.source_object_id}}
          else
            {:protection, {:color, color}}
          end

        apply_single_mod({:layer6, {:grant_keyword, kw}}, mod_idx, acc, eff, state)

      _ ->
        acc
    end
  end

  # CR 613.1b / CR 800.4b: Control-changing effects (`who` already resolved to a player);
  # an object cannot change to the control of a player who has left the game.
  defp apply_single_mod({:layer2, {:set_controller, {:player, pid}}}, _mod_idx, acc, _eff, state) do
    if live_player?(state, pid), do: %{acc | controller_id: pid}, else: acc
  end

  # CR 612.8: An effect that sets a name replaces all names.
  defp apply_single_mod({:layer3, {:set_name, name}}, _mod_idx, acc, _eff, _state) do
    %{acc | name: name, names: nil}
  end

  # CR 205.1a–b / CR 613.1d: Type-changing effects.
  defp apply_single_mod({:layer4, {:type_change, spec}}, _mod_idx, acc, _eff, _state) do
    apply_type_change(acc, spec)
  end

  # CR 613.1e: Color-changing effects (`[]` is colorless, CR 105.2c).
  defp apply_single_mod({:layer5, {:set_colors, colors}}, _mod_idx, acc, _eff, _state) do
    %{acc | colors: colors}
  end

  # CR 613.1f: Ability-removing effects remove printed, intrinsic and earlier-granted
  # abilities; abilities granted later in timestamp order survive (CR 613.7, 613.9).
  defp apply_single_mod({:layer6, :lose_all_abilities}, _mod_idx, acc, _eff, _state) do
    %{acc | abilities: [], keywords: MapSet.new()}
  end

  # CR 702.34a / CR 118.6: Grant flashback even when the card has no mana cost
  # (cost is marked `:unpayable`, while `:flashback` is still present as a keyword).
  defp apply_single_mod(
         {:layer6, {:grant_ability, %{kind: :flashback, cost: :card_mana_cost} = ability}},
         mod_idx,
         acc,
         eff,
         _state
       ) do
    resolved =
      case acc.mana_cost do
        nil -> %{ability | cost: :unpayable}
        mc -> %{ability | cost: [{:mana, mc}]}
      end

    grant_stamped_ability(acc, resolved, eff, mod_idx)
  end

  # CR 702.141a / CR 118.6: Grant encore whose cost equals the card's mana cost
  # (substituting `:unpayable` inside the cost list when the card has no mana cost,
  # preserving the `[Op.cost_element()]` list invariant).
  defp apply_single_mod(
         {:layer6,
          {:grant_ability, %{kind: :activated, encore?: true, cost: raw_cost} = ability}},
         mod_idx,
         acc,
         eff,
         _state
       )
       when is_list(raw_cost) do
    resolved_cost =
      Enum.map(raw_cost, fn
        cost_el when cost_el in [:card_mana_cost, {:mana, :card_mana_cost}] ->
          case acc.mana_cost do
            nil -> :unpayable
            mc -> {:mana, mc}
          end

        other ->
          other
      end)

    grant_stamped_ability(acc, %{ability | cost: resolved_cost}, eff, mod_idx)
  end

  # CR 702.143a / CR 118.7a / CR 118.6: Grant foretell whose cost is the card's mana cost
  # reduced by `red_cost`, skipping cards that already have foretell when `skip_if_has_foretell?`.
  defp apply_single_mod(
         {:layer6,
          {:grant_ability,
           %{kind: :foretell, cost: {:card_mana_cost_reduced, red_cost}} = ability}},
         mod_idx,
         acc,
         eff,
         _state
       )
       when is_map(red_cost) do
    already_has_foretell? =
      Map.get(ability, :skip_if_has_foretell?, false) and
        (MapSet.member?(acc.keywords, :foretell) or
           Enum.any?(acc.abilities, &match?(%{kind: :foretell}, &1)))

    if already_has_foretell? do
      acc
    else
      # CR 702.143a / CR 107.3a / CR 712.8c: Keep `{:card_mana_cost_reduced, red_cost}`
      # deferred until cast time so the reduction applies to the chosen face's mana cost
      # after `{X}` is chosen and substituted (CR 601.2b, 601.2f).
      resolved = Map.delete(ability, :skip_if_has_foretell?)

      grant_stamped_ability(acc, resolved, eff, mod_idx)
    end
  end

  defp apply_single_mod({:layer6, {:grant_ability, ability}}, mod_idx, acc, eff, _state) do
    grant_stamped_ability(acc, ability, eff, mod_idx)
  end

  # CR 613.4a / CR 208.3: Layer 7a P/T CDA. Functions in all zones; on the battlefield
  # gated on `:creature in acc.types` so noncreature permanents still have no P/T.
  defp apply_single_mod({:layer7a, {:set_cda_pt, {p, t}}}, _mod_idx, acc, _eff, _state) do
    if acc.zone != :battlefield or :creature in acc.types do
      %{acc | power: p, toughness: t}
    else
      acc
    end
  end

  # CR 613.4a / CR 208.3: Layer 7a power-only CDA (preserves printed toughness).
  defp apply_single_mod({:layer7a, {:set_cda_power, p}}, _mod_idx, acc, _eff, _state) do
    if acc.zone != :battlefield or :creature in acc.types do
      %{acc | power: p}
    else
      acc
    end
  end

  # CR 613.4b: Effects that set base power and toughness (creatures only, CR 208.3).
  defp apply_single_mod({:layer7b, {:set_base_pt, {p, t}}}, _mod_idx, acc, _eff, _state) do
    if :creature in acc.types, do: %{acc | power: p, toughness: t}, else: acc
  end

  # CR 107.1b: Never clamp negative power or toughness to 0.
  defp apply_single_mod({:layer7c, {:modify_pt, {dp, dt}}}, _mod_idx, acc, _eff, _state) do
    if :creature in acc.types and is_integer(acc.power) and is_integer(acc.toughness) do
      %{acc | power: acc.power + dp, toughness: acc.toughness + dt}
    else
      acc
    end
  end

  defp apply_single_mod({:layer6, :grant_madness_equal_mana_cost}, mod_idx, acc, eff, _state) do
    line = Map.get(eff, :line, 1)
    omit_provenance? = omit_grant_provenance?(eff, acc.object_id)

    madness_ab =
      %{
        id: {:granted_ability, eff.key, mod_idx},
        line: line,
        kind: :madness,
        cost: :mana_cost
      }
      |> apply_grant_provenance(
        omit_provenance?,
        eff.source_object_id,
        Map.get(eff, :source_entity_id),
        line
      )

    %{
      acc
      | abilities: acc.abilities ++ [madness_ab],
        keywords: MapSet.put(acc.keywords, :madness)
    }
  end

  defp apply_single_mod(_other, _mod_idx, acc, _eff, _state), do: acc

  defp stamp_static_group_children(
         %{kind: :static_group, statics: subs} = ab,
         line,
         omit_provenance?,
         from_oid,
         from_eid,
         ts
       )
       when is_list(subs) do
    stamped_subs =
      Enum.map(subs, fn sub ->
        sub
        |> Map.put(:line, line)
        |> Map.put(:granted_timestamp, ts)
        |> apply_grant_provenance(omit_provenance?, from_oid, from_eid, line)
      end)

    %{ab | statics: stamped_subs}
  end

  defp stamp_static_group_children(ab, _line, _omit?, _from_oid, _from_eid, _ts), do: ab

  defp granted_ability_line(%{preserve_line?: true, line: line}, _eff) when is_integer(line),
    do: line

  defp granted_ability_line(_ability, eff), do: Map.get(eff, :line, 1)

  # CR 604.2 / CR 611.3a / SCENARIOS.md (2026-12-10): a static ability that grants an
  # ability to a group its own source belongs to grants it to that source too, and the
  # self-granted ability keeps its grant provenance (`from_object_id`, `from_entity_id`,
  # `from_line`) so it stays told apart from the source's own printed abilities and from
  # grants by other copies of the same permanent.
  #
  # Provenance is omitted only where an effect has no source object, or grants to its own
  # source alone: `filter: :self` statics and carryovers (Station striations under
  # CR 722.2a-b, Threshold and "As long as ..., this creature has ..." statics), keyword
  # counters (CR 122.1b), and floating effects registered with `filter: :self`
  # (`Preme.Effects.VM.build_continuous_reg_events/4`). Everything else keeps provenance,
  # floating effects included: a group grant — a mass effect's locked set may hold the source
  # alone, or nothing but it — grants as a grant, not as a printed ability.
  defp omit_grant_provenance?(eff, target_oid) do
    cond do
      is_nil(eff.source_object_id) -> true
      eff.kind == :kw_counter -> true
      eff.source_object_id != target_oid -> false
      eff.kind in [:static, :carryover] -> eff.filter in [:self, nil]
      true -> eff.filter == :self
    end
  end

  defp apply_grant_provenance(ab, true, _from_oid, _from_eid, _line) do
    # CR 702.165c: an ability gained by any effect is not the object's own printed
    # ability, so `granted?: true` always marks it, whatever provenance is kept.
    ab
    |> Map.delete(:from_object_id)
    |> Map.delete(:from_entity_id)
    |> Map.delete(:from_line)
    |> Map.put(:granted?, true)
  end

  defp apply_grant_provenance(ab, false, from_oid, from_eid, line) do
    ab
    |> Map.put(:from_object_id, from_oid)
    |> Map.put(:from_entity_id, from_eid)
    |> Map.put(:from_line, line)
    |> Map.put(:granted?, true)
  end

  defp grant_stamped_ability(acc, ability, eff, mod_idx) do
    line = granted_ability_line(ability, eff)
    from_oid = eff.source_object_id
    from_eid = Map.get(eff, :source_entity_id)
    omit_provenance? = omit_grant_provenance?(eff, acc.object_id)

    stamped_ab =
      ability
      |> Map.delete(:preserve_line?)
      |> Map.put(:id, {:granted_ability, eff.key, mod_idx})
      |> Map.put(:line, line)
      |> Map.put(:granted_timestamp, eff.timestamp)
      |> apply_grant_provenance(omit_provenance?, from_oid, from_eid, line)
      |> stamp_static_group_children(
        line,
        omit_provenance?,
        from_oid,
        from_eid,
        eff.timestamp
      )

    {kws, extra_trigs} =
      granted_ability_keywords_and_triggers(
        stamped_ab,
        acc,
        omit_provenance?,
        from_oid,
        from_eid,
        line
      )

    %{acc | abilities: acc.abilities ++ [stamped_ab] ++ extra_trigs, keywords: kws}
  end

  defp granted_ability_keywords_and_triggers(
         %{kind: :keyword, keywords: list} = stamped_ab,
         acc,
         omit_provenance?,
         from_oid,
         from_eid,
         line
       )
       when is_list(list) do
    {trigs_from, trigs_from_opts} =
      granted_trigger_provenance(omit_provenance?, from_oid, from_eid, line)

    ab_id = Map.get(stamped_ab, :id)

    trigs =
      list
      |> Enum.with_index()
      |> Enum.flat_map(fn {kw, kw_idx} ->
        Characteristics.synthesize_single_keyword_trigger(
          kw,
          {:granted_ability_keyword_trigger, ab_id, kw_idx},
          line,
          trigs_from,
          trigs_from_opts
        )
      end)
      |> Enum.map(&Map.put(&1, :granted?, true))

    {Enum.reduce(list, acc.keywords, &MapSet.put(&2, &1)), trigs}
  end

  defp granted_ability_keywords_and_triggers(
         %{kind: :suspend} = stamped_ab,
         acc,
         omit_provenance?,
         from_oid,
         from_eid,
         line
       ) do
    {trigs_from, trigs_from_opts} =
      granted_trigger_provenance(omit_provenance?, from_oid, from_eid, line)

    trigs =
      stamped_ab
      |> Map.get(:id)
      |> Characteristics.synthesize_suspend_triggers(line, trigs_from, trigs_from_opts)
      |> Enum.map(&Map.put(&1, :granted?, true))

    {MapSet.put(acc.keywords, :suspend), trigs}
  end

  defp granted_ability_keywords_and_triggers(other, acc, _omit?, _from_oid, _from_eid, _line) do
    {MapSet.union(acc.keywords, ability_keywords(other)), []}
  end

  # CR 611.3a / SCENARIOS.md (2026-12-10): a trigger synthesized from a granted ability
  # names the granting object unless the grant is self-only.
  defp granted_trigger_provenance(true, _from_oid, _from_eid, _line), do: {nil, []}

  defp granted_trigger_provenance(false, from_oid, from_eid, line) do
    {from_oid, [from_entity_id: from_eid, from_line: line]}
  end

  # --- Post-Layer CR 613.11 RuleEffects ---

  defp evaluate_rule_effects(state, working, started) do
    static_rule_effects = collect_static_rule_effects(state, working)
    existing_static_keys = MapSet.new(static_rule_effects, & &1.key)
    carryover_rule_effects = collect_carryover_rule_effects(started, existing_static_keys)
    floating_rule_effects = collect_floating_rule_effects(state)

    # CR 613.6 / PIE finding #2: Look up every effect key directly in `started` (including
    # floating effects and empty locked sets) so an effect that already started in an
    # earlier layer never re-evaluates its condition or filter.
    all_rule_effects = static_rule_effects ++ carryover_rule_effects ++ floating_rule_effects

    base_rules = %{
      RuleEffects.empty()
      | player_keywords: evaluate_player_keywords(state, working, started),
        cant_block: unleash_cant_block_oids(state, working)
    }

    Enum.reduce(all_rule_effects, base_rules, fn eff, acc ->
      apply_rule_effect(eff, acc, state, working, started)
    end)
  end

  # CR 702.98a / CR 509.1b: A permanent with unleash can't block as long as it has a +1/+1 counter.
  defp unleash_cant_block_oids(state, working) do
    Enum.reduce(working, MapSet.new(), fn {oid, entry}, acc ->
      with %GameObject{zone: :battlefield, counters: counters} <- Map.get(state.objects, oid),
           true <- MapSet.member?(entry.keywords, :unleash),
           true <- Map.get(counters, "+1/+1", 0) > 0 do
        MapSet.put(acc, oid)
      else
        _ -> acc
      end
    end)
  end

  defp collect_static_rule_effects(state, working) do
    working
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {oid, entry} ->
      obj = Map.fetch!(state.objects, oid)
      zone_kind = Zones.zone_kind(obj.zone)
      Enum.flat_map(entry.abilities, &ability_rule_effect_entries(&1, oid, entry, zone_kind))
    end)
  end

  defp ability_rule_effect_entries(%{kind: :static} = ab, oid, entry, zone_kind) do
    build_rule_effect_entry(oid, entry, zone_kind, ab, nil)
  end

  defp ability_rule_effect_entries(
         %{kind: :static_group, statics: sub_statics} = ab,
         oid,
         entry,
         zone_kind
       )
       when is_list(sub_statics) do
    sub_statics
    |> Enum.with_index()
    |> Enum.flat_map(fn {sub, sub_idx} ->
      build_rule_effect_entry(oid, entry, zone_kind, sub, {ab.id, sub_idx})
    end)
  end

  defp ability_rule_effect_entries(_ab, _oid, _entry, _zone_kind), do: []

  # CR 613.6 / PIE finding #2: Carry over any non-floating effect with :rule mods that
  # started in an earlier layer even if its static ability was removed in Layer 6.
  defp collect_carryover_rule_effects(started, existing_static_keys) do
    Enum.flat_map(started, &carryover_rule_effect_entry(&1, existing_static_keys))
  end

  defp carryover_rule_effect_entry({{:floating, _}, _record}, _existing_static_keys), do: []

  defp carryover_rule_effect_entry({key, record}, existing_static_keys) do
    started_nonempty? =
      record.condition_met? == true and
        (match?({:player, _}, record.filter) or MapSet.size(record.affected_object_ids) > 0)

    if not MapSet.member?(existing_static_keys, key) and
         has_rule_mod?(record.modifications) and
         started_nonempty? do
      [
        %{
          key: key,
          source_object_id: record.source_object_id,
          controller_id: record.controller_id,
          filter: record.filter,
          condition: nil,
          affected_object_ids: record.affected_object_ids,
          modifications: record.modifications
        }
      ]
    else
      []
    end
  end

  defp collect_floating_rule_effects(state) do
    Enum.flat_map(state.continuous_effects, &floating_rule_effect_entry/1)
  end

  defp floating_rule_effect_entry(%ContinuousEffect{} = eff) do
    if has_rule_mod?(eff.modifications) do
      [
        %{
          kind: :floating,
          key: {:floating, eff.id},
          source_object_id: eff.source_object_id,
          source_entity_id: eff.source_entity_id,
          source_name: eff.source_name,
          controller_id: eff.controller_id,
          duration: eff.duration,
          filter: eff.filter,
          condition: eff.condition,
          affected_object_ids: eff.affected_object_ids,
          modifications: eff.modifications
        }
      ]
    else
      []
    end
  end

  defp apply_rule_effect(%{filter: {:player, _}} = eff, acc, state, working, started) do
    if rule_effect_condition_met?(state, working, started, eff.key, eff) do
      ctrl = effective_controller_id(eff, working)
      players = MapSet.new(affected_players(eff.filter, ctrl, state))
      apply_player_rule_mods(acc, players, ctrl, eff, state, working, eff.modifications)
    else
      acc
    end
  end

  defp apply_rule_effect(eff, acc, state, working, started) do
    oids = resolve_rule_effect_oids(state, working, started, eff)

    if MapSet.size(oids) == 0 do
      acc
    else
      ctrl = effective_controller_id(eff, working)

      apply_rule_mods(
        acc,
        oids,
        ctrl,
        eff.source_object_id,
        Map.get(eff, :duration),
        {state, working},
        eff.modifications
      )
    end
  end

  defp rule_effect_condition_met?(state, working, started, key, eff) do
    case Map.fetch(started, key) do
      {:ok, record} -> record.condition_met? == true
      :error -> condition_met?(state, working, eff)
    end
  end

  defp resolve_rule_effect_oids(state, working, started, eff) do
    case Map.fetch(started, eff.key) do
      {:ok, record} ->
        record.affected_object_ids

      :error ->
        if condition_met?(state, working, eff) do
          resolve_effect_targets(state, working, started, eff)
        else
          MapSet.new()
        end
    end
  end

  # CR 508.1b-c: A planeswalker's controller is the defending player.
  # Use the current layer-2 controller and layer-4 land types.
  defp without_islands(state, working) do
    controllers =
      for {_, %{zone: :battlefield} = land} <- working,
          :land in land.types,
          "Island" in land.subtypes,
          into: MapSet.new(),
          do: land.controller_id

    Enum.reject(GameState.active_players(state), &MapSet.member?(controllers, &1))
  end

  defp restrict_defenders(acc, oids, pids, include_walkers?) do
    prohibited = MapSet.new(pids)

    add = fn map ->
      Enum.reduce(oids, map, fn oid, m ->
        Map.update(m, oid, prohibited, &MapSet.union(&1, prohibited))
      end)
    end

    sr = acc.special_rules

    walkers =
      if include_walkers?,
        do: add.(sr.cant_attack_planeswalkers_of),
        else: sr.cant_attack_planeswalkers_of

    %{
      acc
      | special_rules: %{
          sr
          | cant_attack_player: add.(sr.cant_attack_player),
            cant_attack_planeswalkers_of: walkers
        }
    }
  end

  defp apply_rule_mods(rules, oids, ctrl, source_oid, duration, {state, working}, mods) do
    Enum.reduce(mods, rules, fn
      {:rule, :cant_attack}, acc ->
        %{acc | cant_attack: MapSet.union(acc.cant_attack, oids)}

      {:rule, {:cant_attack_player, :controller}}, acc ->
        restrict_defenders(acc, oids, [ctrl], false)

      {:rule, {:cant_attack_player_or_planeswalkers, :controller}}, acc ->
        restrict_defenders(acc, oids, [ctrl], true)

      {:rule, :defender_requires_island}, acc ->
        restrict_defenders(acc, oids, without_islands(state, working), true)

      {:rule, :cant_block}, acc ->
        %{acc | cant_block: MapSet.union(acc.cant_block, oids)}

      {:rule, :must_attack}, acc ->
        %{acc | must_attack: MapSet.union(acc.must_attack, oids)}

      {:rule, {:must_attack_player, target_pid}}, acc ->
        updated =
          Enum.reduce(oids, acc.must_attack_player, fn oid, map ->
            Map.update(map, oid, MapSet.new([target_pid]), &MapSet.put(&1, target_pid))
          end)

        %{acc | must_attack_player: updated}

      {:rule, :doesnt_untap_in_untap_step}, acc ->
        applies? =
          case duration do
            {:until_next_untap_step, {:player, pid}} -> pid == state.active_player_id
            _ -> true
          end

        if applies? do
          %{acc | doesnt_untap_in_untap_step: MapSet.union(acc.doesnt_untap_in_untap_step, oids)}
        else
          acc
        end

      {:rule, :cant_be_regenerated}, acc ->
        %{acc | cant_be_regenerated: MapSet.union(acc.cant_be_regenerated, oids)}

      {:rule, :max_one_blocker}, acc ->
        special = acc.special_rules

        %{
          acc
          | special_rules: %{
              special
              | max_one_blocker: MapSet.union(special.max_one_blocker, oids)
            }
        }

      {:rule, :must_be_blocked}, acc ->
        updated =
          Enum.reduce(oids, acc.must_be_blocked, fn oid, map ->
            Map.update(map, oid, 1, &(&1 + 1))
          end)

        %{acc | must_be_blocked: updated}

      {:rule, {:block_non_mana_activated_abilities, {:chosen, :card_name}}}, acc ->
        case source_choice(state, source_oid, :card_name) do
          name when is_binary(name) and name != "" ->
            %{acc | blocked_non_mana_names: MapSet.put(acc.blocked_non_mana_names, name)}

          _ ->
            acc
        end

      {:rule, :cant_be_countered}, acc ->
        %{acc | cant_be_countered_ids: MapSet.union(acc.cant_be_countered_ids, oids)}

      {:rule, :can_block_shadow_as_shadow}, acc ->
        %{acc | can_block_shadow_as_shadow: MapSet.union(acc.can_block_shadow_as_shadow, oids)}

      {:rule, :can_block_shadow_ignore}, acc ->
        %{acc | can_block_shadow_ignore: MapSet.union(acc.can_block_shadow_ignore, oids)}

      {:rule, {:can_block_only, pred}}, acc ->
        resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)
        entry = %{pred: resolved_pred, controller_id: ctrl, source_object_id: source_oid}

        updated =
          Enum.reduce(oids, acc.can_block_only, fn oid, map ->
            Map.update(map, oid, [entry], &(&1 ++ [entry]))
          end)

        %{acc | can_block_only: updated}

      {:rule, {:cant_block_attackers, pred}}, acc ->
        resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)
        entry = %{pred: resolved_pred, controller_id: ctrl, source_object_id: source_oid}

        updated =
          Enum.reduce(oids, acc.cant_block_attackers, fn oid, map ->
            Map.update(map, oid, [entry], &(&1 ++ [entry]))
          end)

        %{acc | cant_block_attackers: updated}

      {:rule, {:cant_block_object, attacker_oid}}, acc when is_integer(attacker_oid) ->
        updated =
          Enum.reduce(oids, acc.cant_block_objects, fn oid, map ->
            Map.update(map, oid, MapSet.new([attacker_oid]), &MapSet.put(&1, attacker_oid))
          end)

        %{acc | cant_block_objects: updated}

      {:rule, {:block_additional, n}}, acc when is_integer(n) and n > 0 ->
        sr = acc.special_rules
        updated = add_extra_blocks(sr.extra_blocks, oids, n)
        %{acc | special_rules: %{sr | extra_blocks: updated}}

      {:rule, :block_any_number}, acc ->
        sr = acc.special_rules
        updated = Enum.reduce(oids, sr.extra_blocks, &Map.put(&2, &1, :infinity))
        %{acc | special_rules: %{sr | extra_blocks: updated}}

      {:rule, {:cant_be_blocked_by, pred}}, acc ->
        resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)
        entry = %{pred: resolved_pred, controller_id: ctrl, source_object_id: source_oid}

        updated =
          Enum.reduce(oids, acc.cant_be_blocked_by, fn oid, map ->
            Map.update(map, oid, [entry], &(&1 ++ [entry]))
          end)

        %{acc | cant_be_blocked_by: updated}

      _, acc ->
        acc
    end)
  end

  defp apply_player_rule_mods(rules, players, ctrl, eff, state, working, mods) do
    ctx = %{
      players: players,
      ctrl: ctrl,
      eff: eff,
      source_oid: eff.source_object_id,
      state: state,
      working: working
    }

    Enum.reduce(mods, rules, &apply_player_rule_mod(&1, &2, ctx))
  end

  defp apply_player_rule_mod({:rule, :cant_lose}, acc, %{players: players}) do
    %{acc | cant_lose: MapSet.union(acc.cant_lose, players)}
  end

  defp apply_player_rule_mod({:rule, :cant_win}, acc, %{players: players}) do
    %{acc | cant_win: MapSet.union(acc.cant_win, players)}
  end

  defp apply_player_rule_mod({:rule, :cant_gain_life}, acc, %{players: players}) do
    %{acc | cant_gain_life: MapSet.union(acc.cant_gain_life, players)}
  end

  defp apply_player_rule_mod({:rule, {:set_max_hand_size, :infinity}}, acc, %{players: players}) do
    %{acc | no_max_hand_size: MapSet.union(acc.no_max_hand_size, players)}
  end

  defp apply_player_rule_mod(
         {:rule, {:block_non_mana_activated_abilities, {:chosen, :card_name}}},
         acc,
         %{state: state, source_oid: source_oid}
       ) do
    case source_choice(state, source_oid, :card_name) do
      name when is_binary(name) and name != "" ->
        %{acc | blocked_non_mana_names: MapSet.put(acc.blocked_non_mana_names, name)}

      _ ->
        acc
    end
  end

  defp apply_player_rule_mod(
         {:rule, {:cant_be_countered_filter, pred}},
         acc,
         %{state: state, source_oid: source_oid, ctrl: ctrl}
       ) do
    resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)
    entry = %{filter: resolved_pred, controller_id: ctrl, source_object_id: source_oid}
    %{acc | cant_be_countered_filters: acc.cant_be_countered_filters ++ [entry]}
  end

  defp apply_player_rule_mod(
         {:rule, {:conditional_flash, pred}},
         acc,
         %{
           players: players,
           ctrl: ctrl,
           eff: eff,
           source_oid: source_oid,
           state: state,
           working: working
         }
       ) do
    resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)
    src_obj = source_oid && Map.get(state.objects, source_oid)
    src_lki = source_oid && Map.get(state.lki, source_oid)
    src_eid = resolve_play_permission_source_entity_id(eff, src_obj, src_lki)
    src_name = resolve_play_permission_source_name(eff, working, source_oid, src_obj, src_lki)

    entry = %{
      players: players,
      filter: resolved_pred,
      controller_id: ctrl,
      source_object_id: source_oid,
      source_entity_id: src_eid,
      source_name: src_name
    }

    %{acc | conditional_flash: acc.conditional_flash ++ [entry]}
  end

  defp apply_player_rule_mod({:rule, {:extra_land_plays, n}}, acc, %{players: players})
       when is_integer(n) and n > 0 do
    updated =
      Enum.reduce(players, acc.extra_land_plays, fn pid, map ->
        Map.update(map, pid, n, &(&1 + n))
      end)

    %{acc | extra_land_plays: updated}
  end

  defp apply_player_rule_mod({:rule, {:look_top_of_library, :you}}, acc, %{players: players}) do
    updated =
      Enum.reduce(players, acc.top_of_library_viewers, fn pid, map ->
        Map.update(map, pid, MapSet.new([pid]), &MapSet.put(&1, pid))
      end)

    %{acc | top_of_library_viewers: updated}
  end

  defp apply_player_rule_mod({:rule, {:ignore_landwalk, kw}}, acc, _ctx) when is_atom(kw) do
    %{acc | ignored_landwalks: MapSet.put(acc.ignored_landwalks, kw)}
  end

  defp apply_player_rule_mod({:rule, :cant_cycle}, acc, %{players: players}) do
    %{acc | cant_cycle: MapSet.union(acc.cant_cycle, players)}
  end

  defp apply_player_rule_mod({:rule, {:cycling_cost_reduction, mc}}, acc, %{players: players})
       when is_map(mc) do
    sr = acc.special_rules

    updated =
      Enum.reduce(players, sr.ability_cost_reductions, fn pid, map ->
        Map.update(map, {:cycling, pid}, [mc], &(&1 ++ [mc]))
      end)

    %{acc | special_rules: %{sr | ability_cost_reductions: updated}}
  end

  defp apply_player_rule_mod({:rule, {:ninjutsu_cost_reduction, mc}}, acc, %{players: players})
       when is_map(mc) do
    sr = acc.special_rules

    updated =
      Enum.reduce(players, sr.ability_cost_reductions, fn pid, map ->
        Map.update(map, {:ninjutsu, pid}, [mc], &(&1 ++ [mc]))
      end)

    %{acc | special_rules: %{sr | ability_cost_reductions: updated}}
  end

  defp apply_player_rule_mod({:rule, {:buyback_cost_reduction, mc}}, acc, _ctx)
       when is_map(mc) do
    sr = acc.special_rules
    updated = Map.update(sr.ability_cost_reductions, {:buyback, :all}, [mc], &(&1 ++ [mc]))
    %{acc | special_rules: %{sr | ability_cost_reductions: updated}}
  end

  defp apply_player_rule_mod({:rule, {:dash_cost_reduction, mc}}, acc, %{players: players})
       when is_map(mc) do
    sr = acc.special_rules

    updated =
      Enum.reduce(players, sr.ability_cost_reductions, fn pid, map ->
        Map.update(map, {:dash, pid}, [mc], &(&1 ++ [mc]))
      end)

    %{acc | special_rules: %{sr | ability_cost_reductions: updated}}
  end

  defp apply_player_rule_mod({:rule, {:morph_cost_increase, mc}}, acc, _ctx)
       when is_map(mc) do
    sr = acc.special_rules
    %{acc | special_rules: %{sr | morph_cost_increases: sr.morph_cost_increases ++ [mc]}}
  end

  defp apply_player_rule_mod({:rule, {:foretell_cost_reduction, mc}}, acc, %{players: players})
       when is_map(mc) do
    sr = acc.special_rules

    updated =
      Enum.reduce(players, sr.foretell_cost_reductions, fn pid, map ->
        Map.update(map, pid, [mc], &(&1 ++ [mc]))
      end)

    %{acc | special_rules: %{sr | foretell_cost_reductions: updated}}
  end

  defp apply_player_rule_mod({:rule, :foretell_any_turn}, acc, %{players: players}) do
    sr = acc.special_rules
    %{acc | special_rules: %{sr | foretell_any_turn: MapSet.union(sr.foretell_any_turn, players)}}
  end

  defp apply_player_rule_mod(
         {:rule, {:spend_any_mana, pred}},
         acc,
         %{players: players, ctrl: ctrl, source_oid: source_oid, state: state}
       ) do
    resolved_pred = resolve_chosen_in_filter(pred, state, source_oid)

    entry = %{
      players: players,
      filter: resolved_pred,
      controller_id: ctrl,
      source_object_id: source_oid
    }

    %{acc | mana_of_any_type_spells: acc.mana_of_any_type_spells ++ [entry]}
  end

  defp apply_player_rule_mod({:rule, {:cost_reduction, spec}}, acc, ctx) when is_map(spec) do
    apply_cost_reduction_rule(acc, spec, ctx)
  end

  defp apply_player_rule_mod({:rule, {:cost_increase, spec}}, acc, ctx) when is_map(spec) do
    apply_cost_increase_rule(acc, spec, ctx)
  end

  defp apply_player_rule_mod(
         {:rule, {:alt_cost_permission, spec}},
         acc,
         %{players: players, ctrl: ctrl, source_oid: source_oid}
       )
       when is_map(spec) do
    entry =
      spec
      |> Map.put(:players, players)
      |> Map.put(:controller_id, ctrl)
      |> Map.put(:source_object_id, source_oid)

    %{acc | alt_cost_permissions: acc.alt_cost_permissions ++ [entry]}
  end

  defp apply_player_rule_mod({:rule, {:play_permission, spec}}, acc, ctx) when is_map(spec) do
    apply_play_permission_rule(acc, spec, ctx)
  end

  defp apply_player_rule_mod(_other, acc, _ctx), do: acc

  defp apply_cost_reduction_rule(acc, spec, ctx) do
    case cost_reduction_mana(spec) do
      nil ->
        acc

      mana ->
        %{players: players, ctrl: ctrl, source_oid: source_oid, state: state} = ctx
        filter = spec |> Map.get(:filter, :any) |> resolve_chosen_in_filter(state, source_oid)
        reduces_colored? = Enum.any?([:W, :U, :B, :R, :G, :C], &(Map.get(mana, &1, 0) > 0))

        entry = %{
          kind: :reduce,
          players: players,
          filter: filter,
          mana: mana,
          reduces_colored?: reduces_colored?,
          controller_id: ctrl,
          source_object_id: source_oid
        }

        %{acc | cost_modifiers: acc.cost_modifiers ++ [entry]}
    end
  end

  defp apply_cost_increase_rule(acc, spec, ctx) do
    case cost_reduction_mana(spec) do
      nil ->
        acc

      mana ->
        %{players: players, ctrl: ctrl, source_oid: source_oid, state: state} = ctx
        filter = spec |> Map.get(:filter, :any) |> resolve_chosen_in_filter(state, source_oid)

        entry = %{
          kind: :increase,
          players: players,
          filter: filter,
          mana: mana,
          controller_id: ctrl,
          source_object_id: source_oid
        }

        %{acc | cost_modifiers: acc.cost_modifiers ++ [entry]}
    end
  end

  defp cost_reduction_mana(%{mana: m}) when is_map(m), do: m
  defp cost_reduction_mana(%{amount: amt}) when is_integer(amt) and amt > 0, do: %{generic: amt}
  defp cost_reduction_mana(_), do: nil

  defp apply_play_permission_rule(acc, spec, ctx) do
    %{
      players: players,
      ctrl: ctrl,
      eff: eff,
      source_oid: source_oid,
      state: state,
      working: working
    } = ctx

    src_obj = source_oid && Map.get(state.objects, source_oid)
    src_lki = source_oid && Map.get(state.lki, source_oid)
    src_eid = resolve_play_permission_source_entity_id(eff, src_obj, src_lki)
    src_name = resolve_play_permission_source_name(eff, working, source_oid, src_obj, src_lki)
    affected_list = normalize_affected_list(Map.get(eff, :affected_object_ids))

    resolved_filter =
      spec |> Map.get(:filter, :any) |> resolve_chosen_in_filter(state, source_oid)

    entry =
      spec
      |> Map.put(:filter, resolved_filter)
      |> Map.put(:players, players)
      |> Map.put(:controller_id, ctrl)
      |> Map.put(:source_object_id, source_oid)
      |> Map.put(:source_entity_id, src_eid)
      |> Map.put(:source_name, src_name)
      |> maybe_put_affected_object_ids(affected_list)

    %{acc | play_permissions: acc.play_permissions ++ [entry]}
  end

  defp resolve_play_permission_source_entity_id(eff, src_obj, src_lki) do
    Map.get(eff, :source_entity_id) ||
      (src_obj && src_obj.entity_id) ||
      (src_lki && src_lki.entity_id)
  end

  defp resolve_play_permission_source_name(eff, working, source_oid, src_obj, src_lki) do
    Map.get(eff, :source_name) ||
      working_entry_name(working, source_oid) ||
      object_base_name(src_obj) ||
      lki_name(src_lki)
  end

  defp working_entry_name(working, source_oid) do
    case Map.get(working, source_oid) do
      %{name: n} when is_binary(n) -> n
      _ -> nil
    end
  end

  defp object_base_name(%GameObject{base: %{name: name}}), do: name
  defp object_base_name(_), do: nil

  defp lki_name(%{characteristics: %{name: name}}), do: name
  defp lki_name(_), do: nil

  defp normalize_affected_list(%MapSet{} = set), do: MapSet.to_list(set)
  defp normalize_affected_list(list) when is_list(list), do: list
  defp normalize_affected_list(_), do: []

  defp maybe_put_affected_object_ids(entry, []), do: entry

  defp maybe_put_affected_object_ids(entry, list),
    do: Map.put(entry, :affected_object_ids, list)

  defp build_rule_effect_entry(oid, entry, zone_kind, ab, sub_key) do
    ab_id = Map.get(ab, :id)
    key = if sub_key, do: {:static, oid, sub_key}, else: {:static, oid, ab_id}

    if Characteristics.functions_in_zone?(ab, zone_kind) and has_rule_mod?(ab.modifications) do
      [
        %{
          key: key,
          source_object_id: oid,
          controller_id: entry.controller_id,
          filter: ab.filter,
          condition: Map.get(ab, :condition),
          affected_object_ids: nil,
          modifications: ab.modifications
        }
      ]
    else
      []
    end
  end

  @doc """
  CR 614.12: Evaluates an object that is about to enter as it would exist on the
  battlefield (with the controller, choices and counters given in `template`),
  taking into account its own static abilities and existing continuous effects.
  """
  @spec prospective(GameState.t(), GameObject.t()) :: Characteristics.t()
  def prospective(%GameState{} = state, %GameObject{} = template) do
    oid = state.counters.next_object_id
    temp = %{template | object_id: oid, zone: :battlefield}

    {base_objects, base_zones, base_effects} =
      remove_prospective_origin(state, template.object_id, oid, template.controller_id)

    probe = %{
      state
      | objects: Map.put(base_objects, oid, temp),
        zones: Map.update(base_zones, :battlefield, [oid], &(&1 ++ [oid])),
        continuous_effects: base_effects
    }

    evaluate_object(probe, oid)
  end

  defp remove_prospective_origin(state, old_oid, new_oid, entering_ctrl) do
    case is_integer(old_oid) && Map.get(state.objects, old_oid) do
      %GameObject{zone: origin_zone} ->
        objs = Map.delete(state.objects, old_oid)
        zones = Map.update(state.zones, origin_zone, [], &List.delete(&1, old_oid))

        effects =
          if origin_zone == :stack do
            ContinuousEffect.on_spell_entry(
              state.continuous_effects,
              old_oid,
              new_oid,
              entering_ctrl,
              :prospective
            )
          else
            state.continuous_effects
          end

        {objs, zones, effects}

      _ ->
        {state.objects, state.zones, state.continuous_effects}
    end
  end

  # --- Batch 7 helpers: resolved modifications, type changes, intrinsic mana ---

  @doc """
  CR 707.2 / CR 613.2c: Returns the copiable values of a live object or `%LKI{}`.
  No Foundations effect makes an existing object a copy, so an object's copiable
  values are its starting values: token copies and spell copies are created with
  the copied object's copiable values (plus copy exceptions, CR 707.9) as `base`.
  """
  @spec copiable_values(GameState.t(), GameObject.object_id() | map()) :: CardDefinition.t() | nil
  def copiable_values(%GameState{} = state, oid) when is_integer(oid) do
    case Map.get(state.objects, oid) do
      %GameObject{} = obj -> copiable_values_for_object(obj)
      nil -> state.lki |> Map.get(oid) |> copiable_values_for_object()
    end
  end

  def copiable_values(_state, %{} = obj_or_lki), do: copiable_values_for_object(obj_or_lki)
  def copiable_values(_state, _other), do: nil

  defp copiable_values_for_object(%GameObject{
         face_down?: true,
         zone: zone,
         meta: %{face_down_kind: kind}
       })
       when zone in [:stack, :battlefield] do
    Base.face_down_base_definition(kind)
  end

  defp copiable_values_for_object(%{
         face_down?: true,
         zone: zone,
         face_down_kind: kind
       })
       when zone in [:stack, :battlefield] do
    Base.face_down_base_definition(kind)
  end

  defp copiable_values_for_object(%GameObject{} = obj) do
    case GameObject.effective_copy_base(obj) do
      %CardDefinition{} = base ->
        face = obj.active_face
        {eff_base, _} = CardDefinition.effective_base(base, obj.zone, face)
        flatten_copiable_base(eff_base, obj.zone, face)

      other ->
        other
    end
  end

  defp copiable_values_for_object(%LKI{} = lki) do
    case LKI.effective_copy_base(lki) do
      %CardDefinition{} = base ->
        face = lki.active_face
        {eff_base, _} = CardDefinition.effective_base(base, lki.zone, face)
        flatten_copiable_base(eff_base, lki.zone, face)

      other ->
        other
    end
  end

  defp copiable_values_for_object(%{
         base: %CardDefinition{} = base,
         zone: zone,
         active_face: active_face
       }) do
    face = active_face || 1
    {eff_base, _} = CardDefinition.effective_base(base, zone, face)
    flatten_copiable_base(eff_base, zone, face)
  end

  defp copiable_values_for_object(%{base: base}), do: base
  defp copiable_values_for_object(_), do: nil

  # CR 709.3b / CR 712.8e / CR 716.3b: Copies of a split spell on the stack, an
  # Adventure spell on the stack (face 2), or a modal DFC spell/permanent copy only
  # the active face's characteristics (`layout: "normal", faces: []`).
  defp flatten_copiable_base(%CardDefinition{layout: "split"} = eff_base, :stack, _face),
    do: %{eff_base | layout: "normal", faces: []}

  defp flatten_copiable_base(%CardDefinition{layout: "adventure"} = eff_base, :stack, 2),
    do: %{eff_base | layout: "normal", faces: []}

  defp flatten_copiable_base(%CardDefinition{layout: "modal_dfc"} = eff_base, zone, _face)
       when zone in [:stack, :battlefield],
       do: %{eff_base | layout: "normal", faces: []}

  defp flatten_copiable_base(eff_base, _zone, _face), do: eff_base

  defp live_player?(%GameState{players: players}, pid) when not is_nil(pid) do
    match?(%Preme.Player{lost?: false}, Map.get(players, pid))
  end

  defp live_player?(_state, _pid), do: false

  defp add_extra_blocks(extra_blocks, oids, n) do
    Enum.reduce(oids, extra_blocks, fn oid, map ->
      Map.update(map, oid, n, &increment_extra_block(&1, n))
    end)
  end

  defp increment_extra_block(:infinity, _n), do: :infinity
  defp increment_extra_block(cur, n), do: cur + n

  # Resolves modifications whose values depend on the working state or the source:
  #   * CR 109.5: a static ability's "you" is its source's current (layer-2) controller;
  #   * `{:chosen, :creature_type}` reads the source's "as enters" choice (CR 614.12a);
  #   * granted abilities are stamped with their grantor (`from_*`) and its line.
  defp resolve_mods(mods, eff, working, state) do
    Enum.with_index(mods)
    |> Enum.flat_map(fn
      {{:layer2, {:set_controller, :source_controller}}, _idx} ->
        ctrl = effective_controller_id(eff, working)

        if live_player?(state, ctrl),
          do: [{:layer2, {:set_controller, {:player, ctrl}}}],
          else: []

      {{:layer2, {:set_controller, {:player, pid}}}, _idx} ->
        if live_player?(state, pid), do: [{:layer2, {:set_controller, {:player, pid}}}], else: []

      {{:layer4, {:type_change, spec}}, _idx} ->
        [{:layer4, {:type_change, resolve_chosen_in_spec(spec, state, eff)}}]

      {{:layer7a, {:set_pt_cda, value_expr}}, _idx} ->
        eval_ctx = %{
          controller_id: effective_controller_id(eff, working),
          source_object_id: eff.source_object_id,
          chars_map: working
        }

        n = Eval.eval_int(state, value_expr, eval_ctx, %{})
        [{:layer7a, {:set_cda_pt, {n, n}}}]

      {{:layer7a, {:set_pt_cda_pair, p_expr, t_expr}}, _idx} ->
        eval_ctx = %{
          controller_id: effective_controller_id(eff, working),
          source_object_id: eff.source_object_id,
          chars_map: working
        }

        p = Eval.eval_int(state, p_expr, eval_ctx, %{})
        t = Eval.eval_int(state, t_expr, eval_ctx, %{})
        [{:layer7a, {:set_cda_pt, {p, t}}}]

      {{:layer7a, {:set_cda_power, value_expr}}, _idx} ->
        eval_ctx = %{
          controller_id: effective_controller_id(eff, working),
          source_object_id: eff.source_object_id,
          chars_map: working
        }

        n = Eval.eval_int(state, value_expr, eval_ctx, %{})
        [{:layer7a, {:set_cda_power, n}}]

      {{:layer7c, {:modify_pt_scaled, {dp, dt}, count_expr}}, _idx} ->
        eval_ctx = %{
          controller_id: effective_controller_id(eff, working),
          source_object_id: eff.source_object_id,
          chars_map: working
        }

        n = Eval.eval_int(state, count_expr, eval_ctx, %{})
        [{:layer7c, {:modify_pt, {dp * n, dt * n}}}]

      {mod, _idx} ->
        [mod]
    end)
  end

  defp resolve_chosen_in_spec(%{subtypes: {mode, sts}} = spec, state, eff)
       when mode in [:add, :set] and is_list(sts) do
    chosen = source_choice(state, eff.source_object_id, :creature_type)

    resolved =
      Enum.flat_map(sts, fn
        {:chosen, :creature_type} -> if chosen, do: [chosen], else: []
        st -> [st]
      end)

    %{spec | subtypes: {mode, resolved}}
  end

  defp resolve_chosen_in_spec(spec, _state, _eff), do: spec

  defp source_choice(state, src_oid, key) do
    case src_oid && Map.get(state.objects, src_oid) do
      %GameObject{choices: choices} when is_map(choices) ->
        Map.get(choices, key)

      _ ->
        case src_oid && Map.get(state.lki, src_oid) do
          %{choices: choices} when is_map(choices) -> Map.get(choices, key)
          _ -> nil
        end
    end
  end

  # Replaces `{:subtype, {:chosen, kind}}` with the source's choice; with no choice it
  # becomes `{:unchosen, kind}`, which matches no object (CR 614.12a choices are made
  # before entering, so a source without one chose nothing).
  defp resolve_chosen_in_filter({:subtype, {:chosen, key}}, state, src_oid) do
    case source_choice(state, src_oid, key) do
      nil -> {:unchosen, key}
      st -> {:subtype, st}
    end
  end

  defp resolve_chosen_in_filter({:color, {:chosen, key}}, state, src_oid) do
    case source_choice(state, src_oid, key) do
      nil -> {:unchosen, key}
      color -> {:color, color}
    end
  end

  defp resolve_chosen_in_filter({op, list}, state, src_oid)
       when op in [:and, :or] and is_list(list) do
    {op, Enum.map(list, &resolve_chosen_in_filter(&1, state, src_oid))}
  end

  defp resolve_chosen_in_filter({:not, inner}, state, src_oid),
    do: {:not, resolve_chosen_in_filter(inner, state, src_oid)}

  defp resolve_chosen_in_filter(other, _state, _src_oid), do: other

  # CR 613.8a(b): A static ability's effect exists only while its source still has the
  # ability; effects that already started in an earlier layer continue (CR 613.6).
  defp effect_present?(%{kind: :static, source_object_id: src, presence_id: pid}, working) do
    case Map.get(working, src) do
      %{abilities: abilities} -> Enum.any?(abilities, &(Map.get(&1, :id) == pid))
      _ -> false
    end
  end

  defp effect_present?(_eff, _working), do: true

  # CR 205.1a–b: Sets or adds card types and subtypes. A `{:set, _}` of subtypes replaces
  # only existing subtypes of the same set; setting card types drops subtypes whose card
  # type is gone, and keeps instant and sorcery.
  defp apply_type_change(entry, spec) do
    types = apply_card_type_change(entry.types, Map.get(spec, :card_types, :keep))
    subtype_spec = Map.get(spec, :subtypes, :keep)

    subtypes =
      entry.subtypes
      |> apply_subtype_spec(subtype_spec)
      |> maybe_add_all_creature_types(Map.get(spec, :all_creature_types?, false))

    # CR 205.3d / CR 205.1a: An object can't have a subtype uncorrelated with its card types.
    subtypes = Subtypes.prune_uncorrelated(subtypes, types)

    # CR 305.7: Setting a land's subtype to one or more basic land types (without "in
    # addition to its other types") removes abilities generated from its rules text;
    # intrinsic basic-land mana abilities are added by refresh_intrinsic right after Layer 4.
    if sets_basic_land_type?(subtype_spec, types) do
      %{entry | types: types, subtypes: subtypes, abilities: [], keywords: MapSet.new()}
    else
      %{entry | types: types, subtypes: subtypes}
    end
  end

  defp apply_card_type_change(existing, :keep), do: existing

  defp apply_card_type_change(existing, {:set, ts}) do
    kept = Enum.filter(existing, &(&1 in [:instant, :sorcery] and &1 not in ts))
    ts ++ kept
  end

  defp apply_card_type_change(existing, {:add, ts}) do
    existing ++ Enum.reject(ts, &(&1 in existing))
  end

  defp apply_subtype_spec(existing, :keep), do: existing
  defp apply_subtype_spec(existing, {:set, sts}), do: Subtypes.replace_within_sets(existing, sts)
  defp apply_subtype_spec(existing, {:add, sts}), do: Enum.uniq(existing ++ sts)

  defp maybe_add_all_creature_types(subtypes, flag) do
    if flag do
      existing = MapSet.new(subtypes)
      subtypes ++ Enum.reject(CreatureTypes.all(), &MapSet.member?(existing, &1))
    else
      subtypes
    end
  end

  defp sets_basic_land_type?({:set, sts}, types) when is_list(sts) do
    :land in types and
      Enum.any?(sts, &(&1 in ["Plains", "Island", "Swamp", "Mountain", "Forest"]))
  end

  defp sets_basic_land_type?(_subtype_spec, _types), do: false

  # CR 305.6: Intrinsic basic-land mana abilities follow the working land types after
  # layer 4, so type changes add or remove them and layer 6 can remove them.
  defp refresh_intrinsic(entry) do
    others = Enum.reject(entry.abilities, &(Map.get(&1, :source) == :intrinsic))
    intrinsic = Characteristics.intrinsic_land_abilities(entry.zone, entry.types, entry.subtypes)
    %{entry | abilities: intrinsic ++ others}
  end

  # CR 613.10 / CR 702.11c / CR 613.6: Keywords static abilities give players, consulting
  # `started` so multi-layer static abilities that already began in an earlier layer continue.
  defp evaluate_player_keywords(state, working, started) do
    {from_statics, seen_keys} = collect_static_player_keywords(state, working, started)

    from_statics
    |> apply_carryover_player_keywords(seen_keys, state, working, started)
    |> apply_floating_player_keywords(state, working, started)
  end

  defp collect_static_player_keywords(state, working, started) do
    working
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({%{}, MapSet.new()}, fn {oid, entry}, acc ->
      obj = Map.fetch!(state.objects, oid)

      ctx = %{
        state: state,
        working: working,
        started: started,
        oid: oid,
        entry: entry,
        zone_kind: Zones.zone_kind(obj.zone)
      }

      entry.abilities
      |> Enum.flat_map(&static_ability_key_pairs(&1, oid))
      |> Enum.reduce(acc, &apply_static_player_keyword_entry(&1, &2, ctx))
    end)
  end

  defp static_ability_key_pairs(%{kind: :static} = ab, oid) do
    [{{:static, oid, Map.get(ab, :id)}, ab}]
  end

  defp static_ability_key_pairs(%{kind: :static_group, statics: subs} = ab, oid)
       when is_list(subs) do
    subs
    |> Enum.with_index()
    |> Enum.map(fn {sub, sub_idx} -> {{:static, oid, {ab.id, sub_idx}}, sub} end)
  end

  defp static_ability_key_pairs(_ab, _oid), do: []

  defp apply_static_player_keyword_entry({key, ab}, {acc, seen}, ctx) do
    %{
      state: state,
      working: working,
      started: started,
      oid: oid,
      entry: entry,
      zone_kind: zone_kind
    } = ctx

    player_mods = player_keyword_mods(ab.modifications)

    eff = %{
      controller_id: entry.controller_id,
      source_object_id: oid,
      condition: Map.get(ab, :condition)
    }

    applies? =
      Characteristics.functions_in_zone?(ab, zone_kind) and
        player_mods != [] and
        rule_effect_condition_met?(state, working, started, key, eff)

    if applies? do
      players = affected_players(ab.filter, entry.controller_id, state)
      {grant_player_keywords(acc, players, player_mods, state, oid), MapSet.put(seen, key)}
    else
      {acc, seen}
    end
  end

  defp apply_carryover_player_keywords(from_statics, seen_keys, state, working, started) do
    Enum.reduce(started, from_statics, fn
      {{:floating, _}, _record}, acc ->
        acc

      {key, record}, acc ->
        apply_carryover_player_keyword_entry(key, record, acc, seen_keys, state, working)
    end)
  end

  defp apply_carryover_player_keyword_entry(key, record, acc, seen_keys, state, working) do
    player_mods = player_keyword_mods(record.modifications)

    if not MapSet.member?(seen_keys, key) and player_mods != [] and
         record.condition_met? == true do
      ctrl = effective_controller_id(record, working)
      players = affected_players(record.filter, ctrl, state)
      grant_player_keywords(acc, players, player_mods, state, record.source_object_id)
    else
      acc
    end
  end

  defp apply_floating_player_keywords(from_carryover, state, working, started) do
    Enum.reduce(state.continuous_effects, from_carryover, fn %ContinuousEffect{} = eff, acc ->
      apply_floating_player_keyword_entry(eff, acc, state, working, started)
    end)
  end

  defp apply_floating_player_keyword_entry(eff, acc, state, working, started) do
    player_mods = player_keyword_mods(eff.modifications)
    key = {:floating, eff.id}

    if player_mods != [] and rule_effect_condition_met?(state, working, started, key, eff) do
      players = affected_players(eff.filter, eff.controller_id, state)
      grant_player_keywords(acc, players, player_mods, state, eff.source_object_id)
    else
      acc
    end
  end

  defp player_keyword_mods(mods) do
    Enum.filter(mods, &match?({:player, {:grant_keyword, _}}, &1))
  end

  defp grant_player_keywords(acc, players, player_mods, state, source_oid) do
    Enum.reduce(player_mods, acc, fn {:player, {:grant_keyword, kw}}, acc2 ->
      resolved_kw = resolve_player_keyword_choice(kw, state, source_oid)
      grant_keyword_to_players(acc2, players, resolved_kw)
    end)
  end

  defp resolve_player_keyword_choice({:protection, pred}, state, source_oid) do
    {:protection, resolve_chosen_in_filter(pred, state, source_oid)}
  end

  defp resolve_player_keyword_choice(kw, _state, _source_oid), do: kw

  defp grant_keyword_to_players(acc, players, kw) do
    Enum.reduce(players, acc, fn pid, acc2 ->
      Map.update(acc2, pid, MapSet.new([kw]), &MapSet.put(&1, kw))
    end)
  end

  # CR 800.4a: Players who have left the game (`lost?: true`) are excluded.
  defp affected_players({:player, :you}, nil, _state), do: []

  defp affected_players({:player, :you}, ctrl, state) do
    if ctrl in GameState.active_players(state), do: [ctrl], else: []
  end

  defp affected_players({:player, :opponents}, ctrl, state),
    do: Enum.reject(GameState.active_players(state), &(&1 == ctrl))

  defp affected_players({:player, :all}, _ctrl, state), do: GameState.active_players(state)

  defp affected_players(_filter, _ctrl, _state), do: []

  # --- Helpers ---

  defp resolve_effect_targets(_state, working, _started, %{affected_object_ids: %MapSet{} = oids}) do
    oids
    |> Enum.filter(&Map.has_key?(working, &1))
    |> MapSet.new()
  end

  defp resolve_effect_targets(state, working, _started, %{filter: filter} = eff) do
    src_oid = eff.source_object_id
    norm_filter = filter |> resolve_chosen_in_filter(state, src_oid) |> Match.normalize()
    attached_target = attached_host_oid(state, src_oid)
    ctrl = effective_controller_id(eff, working)

    working
    |> Enum.filter(fn {oid, entry} ->
      ctx = build_layer_filter_ctx(state, oid, entry, ctrl, src_oid, attached_target)
      Match.matches_object?(entry, norm_filter, ctx)
    end)
    |> Enum.map(&elem(&1, 0))
    |> MapSet.new()
  end

  defp attached_host_oid(state, src_oid) when is_integer(src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield, attached_to: target_oid}
      when is_integer(target_oid) and target_oid != src_oid ->
        target_oid

      _ ->
        nil
    end
  end

  defp attached_host_oid(_state, _src_oid), do: nil

  defp build_layer_filter_ctx(state, oid, entry, ctrl, src_oid, attached_target) do
    obj = Map.get(state.objects, oid)
    sd = if obj, do: obj.stack_data || %{}, else: %{}

    %{
      controller_id: ctrl,
      source_object_id: src_oid,
      object_id: oid,
      zone: entry.zone,
      kind: entry.kind,
      face_down?: if(obj, do: obj.face_down?, else: false),
      base: if(obj, do: GameObject.effective_copy_base(obj), else: nil),
      tapped?: if(obj, do: obj.tapped?, else: false),
      in_combat?:
        CombatState.attacking?(state.combat, oid) or CombatState.blocking?(state.combat, oid),
      attacking?: CombatState.attacking?(state.combat, oid),
      counters: if(obj, do: obj.counters, else: %{}),
      attached_to_source?: attached_target != nil and oid == attached_target,
      cast_from_own_hand?: Map.get(sd, :cast_from_own_hand?, false),
      origin_zone: Map.get(sd, :origin_zone),
      spells_cast: state.turn_history.spells_cast
    }
  end

  defp condition_met?(_state, _working, %{condition: nil}), do: true

  defp condition_met?(state, working, %{condition: cond_expr} = eff) do
    ctx = %{
      controller_id: effective_controller_id(eff, working),
      source_object_id: eff.source_object_id,
      chars_map: working
    }

    Eval.eval_bool(state, cond_expr, ctx, %{})
  end

  # CR 109.5 / CR 613.8a: A static ability's "you" tracks its source's current (Layer 2)
  # controller; a floating effect uses its controller fixed at creation (CR 611.2c).
  defp effective_controller_id(%{kind: :floating, controller_id: ctrl}, _working), do: ctrl

  defp effective_controller_id(eff, working) do
    case Map.get(working, eff.source_object_id) do
      %{controller_id: c} when not is_nil(c) -> c
      %{owner_id: o} when not is_nil(o) -> o
      _ -> eff.controller_id
    end
  end

  defp counter_pt_eligible?(%GameObject{zone: zone, kind: kind, counters: counters}, entry) do
    (zone == :battlefield or kind == :card) and
      is_map(counters) and map_size(counters) > 0 and
      :creature in entry.types and
      is_integer(entry.power) and is_integer(entry.toughness)
  end

  defp has_layer_mod?(mods, layer), do: Enum.any?(mods, &(elem(&1, 0) == layer))
  defp has_rule_mod?(mods), do: Enum.any?(mods, &(elem(&1, 0) == :rule))
  defp mods_for_layer(mods, layer), do: Enum.filter(mods, &(elem(&1, 0) == layer))

  @doc """
  CR 707.9 / CR 707.9d / CR 205.3d / CR 208.3: Applies copy exceptions (`add_types`,
  `replace_types`, `add_supertypes`, `remove_supertypes`, `nonlegendary?`,
  `add_subtypes`, `set_pt`, `add_keywords`, `add_abilities`) onto a copied
  `%CardDefinition{}` (updating `faces` front face when present).
  """
  @spec apply_copy_exceptions(CardDefinition.t(), map(), keyword()) :: CardDefinition.t()
  def apply_copy_exceptions(base, exc, opts \\ [])

  def apply_copy_exceptions(%CardDefinition{} = base, exc, _opts)
      when not is_map(exc) or map_size(exc) == 0,
      do: base

  def apply_copy_exceptions(%CardDefinition{} = base, exc, opts) when is_map(exc) do
    src_oid = Keyword.get(opts, :source_object_id)
    src_eid = Keyword.get(opts, :source_entity_id)
    src_line = Keyword.get(opts, :line, 1)

    new_types = resolve_copy_exception_types(base.types, exc)
    new_supertypes = resolve_copy_exception_supertypes(base.supertypes, exc)

    add_subtypes = Map.get(exc, :add_subtypes, [])

    new_subtypes =
      Enum.uniq(base.subtypes ++ add_subtypes)
      |> Subtypes.prune_uncorrelated(new_types)

    {new_power, new_toughness, strip_pt_cdas?} =
      resolve_copy_exception_pt(base.power, base.toughness, exc)

    new_loyalty = if :planeswalker in new_types, do: base.loyalty
    new_defense = if :battle in new_types, do: base.defense

    # CR 707.9d: Only strip CDAs defining a characteristic that the copy exception itself sets.
    # Noncreature battlefield P/T and Changeling subtypes are already suppressed during layer evaluation
    # (CR 208.3 / CR 205.3d), so copiable values retain P/T, P/T CDAs, and Changeling unless overridden.
    existing_abilities = maybe_strip_pt_cdas(base.abilities, strip_pt_cdas?)

    base_count = length(existing_abilities)
    kw_abilities = copy_exception_keyword_abilities(exc, src_oid, base_count, src_line)
    add_abilities = copy_exception_added_abilities(exc, src_oid, src_eid, base_count, src_line)
    new_abilities = existing_abilities ++ kw_abilities ++ add_abilities

    updated_faces =
      case base.faces do
        [f1 | rest] ->
          [
            %{
              f1
              | supertypes: new_supertypes,
                types: new_types,
                subtypes: new_subtypes,
                power: new_power,
                toughness: new_toughness,
                loyalty: new_loyalty,
                defense: new_defense,
                abilities: new_abilities
            }
            | rest
          ]

        other ->
          other
      end

    %{
      base
      | supertypes: new_supertypes,
        types: new_types,
        subtypes: new_subtypes,
        power: new_power,
        toughness: new_toughness,
        loyalty: new_loyalty,
        defense: new_defense,
        abilities: new_abilities,
        faces: updated_faces
    }
  end

  defp resolve_copy_exception_types(base_types, exc) do
    case Map.get(exc, :replace_types) do
      types when is_list(types) and types != [] ->
        Enum.uniq(types ++ Map.get(exc, :add_types, []))

      _ ->
        Enum.uniq(base_types ++ Map.get(exc, :add_types, []))
    end
  end

  defp resolve_copy_exception_supertypes(base_sus, exc) do
    add_sus = Map.get(exc, :add_supertypes, [])

    rem_sus =
      Map.get(exc, :remove_supertypes, []) ++
        if(Map.get(exc, :nonlegendary?, false), do: [:legendary], else: [])

    Enum.uniq(base_sus ++ add_sus) -- rem_sus
  end

  defp resolve_copy_exception_pt(power, toughness, exc) do
    case Map.get(exc, :set_pt) do
      {p, t} when is_integer(p) and is_integer(t) ->
        {p, t, true}

      _ ->
        {power, toughness, false}
    end
  end

  defp maybe_strip_pt_cdas(abilities, false), do: abilities

  defp maybe_strip_pt_cdas(abilities, true) do
    Enum.flat_map(abilities, &strip_pt_cda_ability/1)
  end

  defp strip_pt_cda_ability(%{kind: :static, modifications: mods} = ab) when is_list(mods) do
    case Enum.reject(mods, &pt_cda_mod?/1) do
      [] -> []
      kept -> [%{ab | modifications: kept}]
    end
  end

  defp strip_pt_cda_ability(%{kind: :static_group, statics: subs} = ab) when is_list(subs) do
    case Enum.flat_map(subs, &strip_pt_cda_ability/1) do
      [] -> []
      kept -> [%{ab | statics: kept}]
    end
  end

  defp strip_pt_cda_ability(other), do: [other]

  defp pt_cda_mod?({:layer7a, {:set_pt_cda, _}}), do: true
  defp pt_cda_mod?({:layer7a, {:set_pt_cda_pair, _, _}}), do: true
  defp pt_cda_mod?({:layer7a, {:set_cda_power, _}}), do: true
  defp pt_cda_mod?(_), do: false

  defp copy_exception_keyword_abilities(exc, src_oid, base_count, src_line) do
    case Map.get(exc, :add_keywords, []) do
      [] ->
        []

      add_keywords ->
        [
          %{
            id: {:copy_exception, src_oid, base_count, :keywords},
            kind: :keyword,
            keywords: add_keywords,
            line: src_line,
            copy_added?: true
          }
        ]
    end
  end

  defp copy_exception_added_abilities(exc, src_oid, src_eid, base_count, src_line) do
    exc
    |> Map.get(:add_abilities, [])
    |> Enum.with_index(1)
    |> Enum.map(fn {ab, idx} ->
      ab
      |> Map.put(:id, {:copy_exception, src_oid, base_count + idx})
      |> Map.put(:line, Map.get(ab, :line) || src_line)
      |> Map.put(:from_object_id, src_oid)
      |> Map.put(:from_entity_id, src_eid)
      |> Map.put(:from_line, src_line)
      |> Map.put(:copy_added?, true)
    end)
  end
end
