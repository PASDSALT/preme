defmodule Preme.Targeting do
  @moduledoc """
  Unified target legality, selection validation, CR 608.2b resolution
  revalidation, retargeting, divided-target helpers, and Aura attachment checks
  (CR 115, CR 303.4, CR 601.2c–d, CR 602.2b, CR 603.3d, CR 608.2b, CR 704.5m).

  ## Key invariants

  * **Stack object vs. source object:** Keeps `stack_object_id` (excluded by the
    CR 115.5 self-targeting prohibition) distinct from `source_object_id` (used
    by `:self`, `:other`, `:attached`, protection/hexproof quality checks, and
    source power), so activated and triggered abilities can legally target their
    source permanent while excluding themselves on `:stack`.
  * **Targeting restrictions vs. attachment:** `can_be_targeted?/4` enforces
    protection (CR 702.16b, CR 702.16j), shroud (CR 702.18a), and hexproof /
    hexproof from a quality (CR 702.11b–e). Ward (CR 702.21a) is intentionally
    not enforced here because ward is a triggered ability that counters unless
    paid rather than a targeting restriction. For Aura attachment without
    casting (CR 303.4f) and state-based attachment checks (CR 704.5m), callers
    invoke `matches_filter?/5` with `attachment?: true`, bypassing shroud and
    hexproof while still enforcing CR 303.4d self-enchantment exclusion and
    CR 702.16c–d/j/n protection (respecting self-exempt Auras).
  * **Cross-slot dependencies and group constraints:** Supports `:different_controllers`
    and `:same_zone` slot constraints alongside cross-slot filters
    (`:not_in_slot`, `:attached_to_slot`, `{:controller, {:slot, _}}`) across
    satisfiability checks, prompt-bound tightening, CR 608.2b revalidation,
    partial target changes for copies (CR 115.7d–f, CR 707.10c), and full
    `:change_all` retargeting (CR 115.7a, CR 115.8).
  """

  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.RuleEffects
  alias Preme.Stack.TargetGroup
  alias Preme.TargetSpec
  alias Preme.TurnHistory

  @typedoc """
  Evaluation context describing the targeting spell or ability.

  Includes required `:controller_id` plus optional `:stack_object_id` (for
  CR 115.5 self-exclusion), source metadata (`:source_object_id`,
  `:source_entity_id`, `:source_chars`, `:source_lki`, `:choices`),
  `:attachment?` (switches `matches_filter?/5` into CR 303.4f / CR 704.5m
  attachment mode), `:triggering_player_id`, `:x_value`, cross-slot target maps
  (`:chosen_targets`, `:valid_targets`), and `:changed_slots` (for CR 115.7d–e
  unchanged-target checks).
  """
  @type context :: %{
          required(:controller_id) => Player.id(),
          optional(:stack_object_id) => GameObject.object_id() | nil,
          optional(:source_object_id) => GameObject.object_id() | nil,
          optional(:source_entity_id) => non_neg_integer() | nil,
          optional(:source_chars) => Characteristics.t() | nil,
          optional(:source_lki) => Preme.LKI.t() | nil,
          optional(:attachment?) => boolean(),
          optional(:triggering_player_id) => Player.id() | nil,
          optional(:x_value) => non_neg_integer() | nil,
          optional(:chosen_targets) => map(),
          optional(:valid_targets) => map(),
          optional(:changed_slots) => MapSet.t(atom()),
          optional(:choices) => map()
        }

  @typedoc "Optional precomputed `object_id => %Preme.Characteristics{}` cache (`nil` computes lazily)."
  @type chars_map :: %{optional(GameObject.object_id()) => Characteristics.t()} | nil

  @doc """
  Returns all currently legal `target_ref`s for `spec` in `state` under `ctx`.

  Narrows candidates by the normalized filter's zone/player scope before testing
  each active player and sorted object ID via `valid_target?/5`, enforcing
  CR 115.5 self-exclusion, targeting restrictions, and exclusion of lost players.
  """
  @spec legal_targets(GameState.t(), TargetSpec.t(), context(), chars_map()) ::
          [TargetSpec.target_ref()]
  def legal_targets(%GameState{} = state, %TargetSpec{filter: filter}, ctx, chars_map \\ nil) do
    cm = chars_map || Characteristics.all(state)
    norm_filter = Predicate.normalize(filter)
    {players?, zones} = filter_target_scope(norm_filter)

    player_refs =
      if players? do
        state
        |> GameState.active_players()
        |> Enum.map(&{:player, &1})
      else
        []
      end

    object_refs =
      state
      |> candidate_object_ids(zones, ctx)
      |> Enum.sort()
      |> Enum.map(&{:object, &1})

    Enum.filter(player_refs ++ object_refs, &valid_target?(state, norm_filter, &1, ctx, cm))
  end

  defp candidate_object_ids(%GameState{objects: objects}, :all, _ctx), do: Map.keys(objects)
  defp candidate_object_ids(_state, [], _ctx), do: []

  defp candidate_object_ids(%GameState{} = state, [single], ctx) do
    zone_oids_for_kind(state, single, ctx)
  end

  defp candidate_object_ids(%GameState{} = state, kinds, ctx) do
    kinds
    |> Enum.flat_map(&zone_oids_for_kind(state, &1, ctx))
    |> Enum.uniq()
  end

  defp zone_oids_for_kind(%GameState{zones: zones}, z, _ctx)
       when z in [:battlefield, :stack, :exile, :command] do
    Map.get(zones, z, [])
  end

  defp zone_oids_for_kind(%GameState{zones: zones} = state, :your_graveyard, ctx) do
    case Map.get(ctx, :controller_id) do
      nil -> zone_oids_for_kind(state, :graveyard, ctx)
      pid -> Map.get(zones, {:graveyard, pid}, [])
    end
  end

  defp zone_oids_for_kind(%GameState{zones: zones} = state, :your_hand, ctx) do
    case Map.get(ctx, :controller_id) do
      nil -> zone_oids_for_kind(state, :hand, ctx)
      pid -> Map.get(zones, {:hand, pid}, [])
    end
  end

  defp zone_oids_for_kind(%GameState{zones: zones, turn_order: order}, kind, _ctx)
       when kind in [:graveyard, :hand, :library] do
    Enum.flat_map(order, &Map.get(zones, {kind, &1}, []))
  end

  defp filter_target_scope(pred) when pred in [:player, :opponent, :controller],
    do: {true, []}

  defp filter_target_scope(pred)
       when pred in [:permanent, :attached, :attacking, :attacking_or_blocking],
       do: {false, [:battlefield]}

  defp filter_target_scope(pred)
       when pred in [
              :spell,
              :cast_spell,
              :cast_from_own_hand,
              :stack_object,
              :activated_ability,
              :triggered_ability
            ],
       do: {false, [:stack]}

  defp filter_target_scope({:first_spell_cast_this_turn, _}), do: {false, [:stack]}

  defp filter_target_scope({:in_zone, z})
       when z in [
              :battlefield,
              :stack,
              :graveyard,
              :your_graveyard,
              :your_hand,
              :exile,
              :command,
              :hand,
              :library
            ],
       do: {false, [z]}

  defp filter_target_scope(:any), do: {true, :all}
  defp filter_target_scope({:not_in_slot, _}), do: {true, :all}

  defp filter_target_scope({:and, preds}) when is_list(preds) and preds != [] do
    if List.improper?(preds) do
      {true, :all}
    else
      Enum.reduce(preds, {true, :all}, fn p, {p_acc, z_acc} ->
        {p_sub, z_sub} = filter_target_scope(p)
        {p_acc and p_sub, intersect_zone_scopes(z_acc, z_sub)}
      end)
    end
  end

  defp filter_target_scope({:or, preds}) when is_list(preds) and preds != [] do
    if List.improper?(preds) do
      {true, :all}
    else
      Enum.reduce(preds, {false, []}, fn p, {p_acc, z_acc} ->
        {p_sub, z_sub} = filter_target_scope(p)
        {p_acc or p_sub, union_zone_scopes(z_acc, z_sub)}
      end)
    end
  end

  # Fail open for any unrecognized predicate so adding new player or object predicates
  # to `Preme.Predicate.Match` can never silently hide valid targets.
  defp filter_target_scope(_other), do: {true, :all}

  defp intersect_zone_scopes(:all, z), do: z
  defp intersect_zone_scopes(z, :all), do: z

  defp intersect_zone_scopes(z1, z2) do
    left = Enum.filter(z1, &zone_covered_by?(&1, z2))
    right = Enum.filter(z2, &narrow_zone_in_broad?(&1, z1))
    left ++ right
  end

  defp zone_covered_by?(z, list) do
    z in list or broad_zone(z) in list
  end

  defp narrow_zone_in_broad?(z, list) do
    z not in list and broad_zone(z) in list
  end

  defp broad_zone(:your_graveyard), do: :graveyard
  defp broad_zone(:your_hand), do: :hand
  defp broad_zone(_), do: nil

  defp union_zone_scopes(:all, _), do: :all
  defp union_zone_scopes(_, :all), do: :all
  defp union_zone_scopes(z1, z2), do: Enum.uniq(z1 ++ z2)

  @doc """
  Checks whether a single `target_ref` (`{:object, oid}` or `{:player, pid}`) is
  a legal target for `spec_or_filter` under `ctx`.

  Requires both `matches_filter?/5` and `can_be_targeted?/4` to succeed.
  """
  @spec valid_target?(
          GameState.t(),
          TargetSpec.t() | Predicate.t(),
          TargetSpec.target_ref(),
          context(),
          chars_map()
        ) :: boolean()
  def valid_target?(state, spec_or_filter, target_ref, ctx, chars_map \\ nil)

  def valid_target?(state, %TargetSpec{filter: filter}, target_ref, ctx, chars_map) do
    valid_target?(state, filter, target_ref, ctx, chars_map)
  end

  def valid_target?(%GameState{} = state, filter, target_ref, ctx, chars_map) do
    matches_filter?(state, filter, target_ref, ctx, chars_map) and
      can_be_targeted?(state, target_ref, ctx, chars_map)
  end

  @doc """
  Checks keyword targeting restrictions on `target_ref` when choosing or
  revalidating targets (CR 702.11b–e, CR 702.16b, CR 702.16j, CR 702.18a).

  Enforces:
    * **Protection** (including `{:protection, :everything}`) on battlefield
      permanents and players, blocking sources of the protected quality
      regardless of controller.
    * **Shroud** on battlefield permanents and players, blocking all spells and
      abilities regardless of controller.
    * **Hexproof** (and hexproof from a quality on permanents), blocking spells
      and abilities controlled by opponents.

  Ward (CR 702.21a) is a triggered ability rather than a targeting restriction
  and is not checked here. Non-battlefield objects return `true` (CR 113.6).
  For Aura attachment without casting (CR 303.4f / CR 704.5m), call
  `matches_filter?/5` with `attachment?: true` instead.
  """
  @spec can_be_targeted?(GameState.t(), TargetSpec.target_ref(), context(), chars_map()) ::
          boolean()
  def can_be_targeted?(state, target_ref, ctx, chars_map \\ nil)

  def can_be_targeted?(%GameState{} = state, {:object, oid}, ctx, chars_map)
      when is_integer(oid) do
    case Map.fetch(state.objects, oid) do
      # CR 113.6: Protection, shroud, and hexproof on permanents function only on the battlefield.
      {:ok, %GameObject{zone: :battlefield}} ->
        target_chars =
          case chars_map do
            %{^oid => c} -> c
            _ -> Characteristics.get!(state, oid)
          end

        src_ctrl = Map.get(ctx, :controller_id)

        cond do
          # CR 702.16b / CR 702.16j: Protection blocks targeting from sources of the protected
          # quality regardless of controller.
          blocked_by_protection?(state, target_chars.keywords, ctx, chars_map) ->
            false

          # CR 702.18a: Shroud blocks targeting by any spell or ability, regardless of controller.
          MapSet.member?(target_chars.keywords, :shroud) ->
            false

          target_chars.controller_id == src_ctrl ->
            true

          true ->
            not blocked_by_hexproof?(state, target_chars.keywords, ctx, chars_map)
        end

      _ ->
        true
    end
  end

  # CR 702.11c / CR 702.16b / CR 613.10: A player with protection can't be targeted by
  # spells or abilities of the protected quality (regardless of controller); a player with
  # hexproof can't be targeted by spells or abilities their opponents control.
  def can_be_targeted?(%GameState{} = state, {:player, pid}, ctx, chars_map) do
    src_ctrl = Map.get(ctx, :controller_id)
    rules = Characteristics.rule_effects(state)
    player_kws = Map.get(rules.player_keywords, pid, MapSet.new())

    cond do
      blocked_by_protection?(state, player_kws, ctx, chars_map) ->
        false

      # CR 702.18a: A player with shroud cannot be targeted by any spell or ability.
      RuleEffects.player_has_keyword?(rules, pid, :shroud) ->
        false

      src_ctrl == pid ->
        true

      true ->
        not RuleEffects.player_has_keyword?(rules, pid, :hexproof)
    end
  end

  def can_be_targeted?(_state, _target_ref, _ctx, _chars_map), do: true

  # CR 506.4 / CR 508.1k / CR 509.1g: an attacking or blocking creature.
  defp in_combat?(
         %GameState{combat: %Preme.CombatState{attackers: attackers, blockers: blockers}},
         oid
       ) do
    Map.has_key?(attackers, oid) or Map.has_key?(blockers, oid)
  end

  defp in_combat?(_state, _oid), do: false

  defp blocked_by_protection?(state, keywords, ctx, chars_map) do
    cond do
      not Characteristics.has_protection_keyword?(keywords) ->
        false

      MapSet.member?(keywords, {:protection, :everything}) ->
        true

      true ->
        source_protected_from?(state, keywords, ctx, chars_map)
    end
  end

  defp source_protected_from?(state, keywords, ctx, chars_map) do
    src_oid = Map.get(ctx, :source_object_id)

    case resolve_source_chars_and_obj(state, src_oid, ctx, chars_map) do
      {:ok, src_chars, src_obj} ->
        src_ctx = build_source_quality_context(src_obj, src_oid, ctx)
        exempt_oid = if Map.get(ctx, :attachment?, false), do: src_oid, else: nil
        Characteristics.protected_from?(keywords, src_chars, src_ctx, exempt_oid)

      :error ->
        false
    end
  end

  defp blocked_by_hexproof?(state, keywords, ctx, chars_map) do
    if MapSet.member?(keywords, :hexproof) do
      true
    else
      Enum.any?(keywords, fn
        {:hexproof_from, quality_pred} ->
          source_matches_quality?(state, quality_pred, ctx, chars_map)

        _ ->
          false
      end)
    end
  end

  defp source_matches_quality?(state, quality_pred, ctx, chars_map) do
    src_oid = Map.get(ctx, :source_object_id)

    case resolve_source_chars_and_obj(state, src_oid, ctx, chars_map) do
      {:ok, src_chars, src_obj} ->
        pred_ctx = build_source_quality_context(src_obj, src_oid, ctx)
        Predicate.matches_object?(src_chars, Predicate.normalize(quality_pred), pred_ctx)

      :error ->
        false
    end
  end

  defp build_source_quality_context(src_obj, src_oid, ctx) do
    if is_map(src_obj) do
      Predicate.context_for_object(src_obj, %{controller_id: Map.get(ctx, :controller_id)})
    else
      %{
        controller_id: Map.get(ctx, :controller_id),
        object_id: src_oid,
        zone: :stack,
        kind: :card,
        tapped?: false
      }
    end
  end

  # CR 208.3 / CR 107.2 / CR 608.2h: Branch explicitly on whether `source_oid` is still
  # live in `state.objects`. A live permanent with `power == nil` (e.g. noncreature) uses 0,
  # never stale LKI; LKI is consulted only when the source has left its zone.
  defp resolve_source_power(state, ctx, chars_map) do
    src_oid = Map.get(ctx, :source_object_id)

    if is_integer(src_oid) and Map.has_key?(state.objects, src_oid) do
      chars = fetch_object_chars!(state, src_oid, chars_map)
      normalize_power(chars.power)
    else
      resolve_lki_source_power(state, src_oid, ctx)
    end
  end

  defp resolve_lki_source_power(state, src_oid, ctx) do
    case fetch_lki_characteristics(state, src_oid, ctx) do
      {:ok, %Characteristics{power: power}, _lki} -> normalize_power(power)
      :error -> nil
    end
  end

  defp fetch_lki_characteristics(state, src_oid, ctx) do
    state_lki = if is_integer(src_oid), do: Map.get(state.lki, src_oid), else: nil

    with :error <- lki_entry_characteristics(state_lki) do
      lki_entry_characteristics(Map.get(ctx, :source_lki))
    end
  end

  defp lki_entry_characteristics(%{characteristics: %Characteristics{} = chars} = lki),
    do: {:ok, chars, lki}

  defp lki_entry_characteristics(_), do: :error

  defp normalize_power(power) when is_integer(power), do: power
  defp normalize_power(_), do: 0

  defp fetch_object_chars!(state, oid, chars_map) do
    case chars_map do
      %{^oid => %Characteristics{} = c} -> c
      _ -> Characteristics.get!(state, oid)
    end
  end

  defp resolve_source_entity_id(state, ctx) do
    case Map.get(ctx, :source_entity_id) do
      eid when is_integer(eid) ->
        eid

      _ ->
        src_oid = Map.get(ctx, :source_object_id)

        case (is_integer(src_oid) &&
                (Map.get(state.objects, src_oid) || Map.get(state.lki, src_oid))) ||
               Map.get(ctx, :source_lki) do
          %{entity_id: eid} when is_integer(eid) -> eid
          _ -> nil
        end
    end
  end

  defp resolve_source_chars_and_obj(state, src_oid, ctx, chars_map) do
    case Map.get(ctx, :source_chars) do
      %Characteristics{} = chars ->
        {:ok, chars, lookup_source_obj_or_lki(state, src_oid, ctx)}

      _ ->
        resolve_source_chars_by_oid(state, src_oid, ctx, chars_map)
    end
  end

  defp resolve_source_chars_by_oid(state, src_oid, ctx, chars_map) when is_integer(src_oid) do
    case chars_map do
      %{^src_oid => %Characteristics{} = chars} ->
        {:ok, chars, lookup_source_obj_or_lki(state, src_oid, ctx)}

      _ ->
        resolve_live_or_lki_source_chars(state, src_oid, ctx)
    end
  end

  defp resolve_source_chars_by_oid(_state, _src_oid, ctx, _chars_map) do
    lki_entry_characteristics(Map.get(ctx, :source_lki))
  end

  defp lookup_source_obj_or_lki(state, src_oid, ctx) when is_integer(src_oid) do
    Map.get(state.objects, src_oid) || Map.get(state.lki, src_oid) || Map.get(ctx, :source_lki)
  end

  defp lookup_source_obj_or_lki(_state, _src_oid, ctx) do
    Map.get(ctx, :source_lki)
  end

  defp resolve_live_or_lki_source_chars(state, src_oid, ctx) do
    case Map.fetch(state.objects, src_oid) do
      {:ok, obj} ->
        case Characteristics.get(state, src_oid) do
          {:ok, chars} -> {:ok, chars, obj}
          _ -> :error
        end

      :error ->
        fetch_lki_characteristics(state, src_oid, ctx)
    end
  end

  @doc """
  Checks whether `target_ref` satisfies the zone, identity, and characteristic
  filter of `spec_or_filter` without applying shroud or hexproof checks.

  Shared by targeting (`valid_target?/5`) and Aura attachment checks (CR 303.4f,
  CR 704.5m). Always rejects lost players, missing objects, and CR 115.5
  self-targeting (`oid == ctx.stack_object_id`). When `ctx[:attachment?]` is
  `true`, also enforces CR 303.4d self-enchantment exclusion
  (`oid == ctx.source_object_id`) and CR 702.16c–d/j/n protection against
  attachment (for both battlefield permanents and players, honoring self-exempt
  Auras) while still bypassing shroud and hexproof.
  """
  @spec matches_filter?(
          GameState.t(),
          TargetSpec.t() | Predicate.t(),
          TargetSpec.target_ref(),
          context(),
          chars_map()
        ) :: boolean()
  def matches_filter?(state, spec_or_filter, target_ref, ctx, chars_map \\ nil)

  def matches_filter?(state, %TargetSpec{filter: filter}, target_ref, ctx, chars_map) do
    matches_filter?(state, filter, target_ref, ctx, chars_map)
  end

  def matches_filter?(%GameState{} = state, filter, {:object, oid}, ctx, chars_map)
      when is_integer(oid) do
    if self_excluded_object?(oid, ctx) do
      false
    else
      case Map.fetch(state.objects, oid) do
        {:ok, %GameObject{} = obj} ->
          matches_live_object?(state, filter, oid, obj, ctx, chars_map)

        :error ->
          false
      end
    end
  end

  def matches_filter?(%GameState{} = state, filter, {:player, pid}, ctx, chars_map) do
    matches_player_filter?(state, filter, pid, ctx, chars_map)
  end

  def matches_filter?(_state, _filter, _other, _ctx, _chars_map), do: false

  defp matches_player_filter?(state, filter, pid, ctx, chars_map) do
    case Map.get(state.players, pid) do
      %Player{lost?: false} ->
        if player_attachment_blocked_by_protection?(state, pid, ctx, chars_map) do
          false
        else
          pred_ctx = %{
            controller_id: Map.get(ctx, :controller_id),
            chosen_targets: Map.get(ctx, :chosen_targets, %{}),
            triggering_player_id: Map.get(ctx, :triggering_player_id)
          }

          Predicate.matches_player?(pid, Predicate.normalize(filter), pred_ctx)
        end

      _ ->
        false
    end
  end

  defp player_attachment_blocked_by_protection?(state, pid, ctx, chars_map) do
    if Map.get(ctx, :attachment?, false) do
      rules = Characteristics.rule_effects(state)
      player_kws = Map.get(rules.player_keywords, pid, MapSet.new())
      blocked_by_protection?(state, player_kws, ctx, chars_map)
    else
      false
    end
  end

  defp self_excluded_object?(oid, ctx) do
    stack_oid = Map.get(ctx, :stack_object_id)

    # CR 115.5: A spell or ability on the stack is an illegal target for itself.
    # CR 303.4d: An Aura can't enchant itself.
    (stack_oid != nil and oid == stack_oid) or
      (Map.get(ctx, :attachment?, false) and oid == Map.get(ctx, :source_object_id))
  end

  defp matches_live_object?(state, filter, oid, obj, ctx, chars_map) do
    chars = lookup_object_chars!(state, oid, chars_map)

    if attachment_blocked_by_protection?(state, obj, chars, ctx, chars_map) do
      false
    else
      pred_ctx = build_object_predicate_context(state, oid, obj, ctx, chars_map)
      Predicate.matches_object?(chars, Predicate.normalize(filter), pred_ctx)
    end
  end

  # CR 702.16c–d / CR 702.16j / CR 702.16n: Protection blocks enchanting/equipping even without
  # targeting (CR 303.4f), respecting self-exempt Auras (`{:exempt, aura_oid}`).
  defp attachment_blocked_by_protection?(state, obj, chars, ctx, chars_map) do
    Map.get(ctx, :attachment?, false) and obj.zone == :battlefield and
      blocked_by_protection?(state, chars.keywords, ctx, chars_map)
  end

  defp build_object_predicate_context(state, oid, obj, ctx, chars_map) do
    host_oid = resolve_source_attached_host_oid(state, ctx)

    base_pred_ctx = %{
      controller_id: Map.get(ctx, :controller_id),
      owner_id: obj.owner_id,
      source_object_id: Map.get(ctx, :source_object_id),
      source_entity_id: resolve_source_entity_id(state, ctx),
      source_power: resolve_source_power(state, ctx, chars_map),
      triggering_player_id: Map.get(ctx, :triggering_player_id),
      chosen_targets: Map.get(ctx, :chosen_targets, %{}),
      attached_to: obj.attached_to,
      attached_to_source?: not is_nil(host_oid) and oid == host_oid,
      object_id: oid,
      entity_id: obj.entity_id,
      zone: obj.zone,
      kind: obj.kind,
      tapped?: obj.tapped?,
      face_down?: obj.face_down?,
      base: GameObject.effective_copy_base(obj),
      stack_data: obj.stack_data,
      counters: obj.counters,
      in_combat?: in_combat?(state, oid),
      attacking?: CombatState.attacking?(state.combat, oid),
      single_target?: single_target?(obj),
      damage_pairs: state.turn_history.damage_dealt_this_turn,
      put_in_graveyard_this_turn?:
        TurnHistory.put_in_graveyard_this_turn?(state.turn_history, oid),
      x_value: Map.get(ctx, :x_value),
      choices: resolve_source_choices(state, ctx)
    }

    base_pred_ctx = maybe_put_ability_source(base_pred_ctx, state, obj, ctx, chars_map)

    case Map.fetch(ctx, :valid_targets) do
      {:ok, vt} -> Map.put(base_pred_ctx, :valid_targets, vt)
      :error -> base_pred_ctx
    end
  end

  defp maybe_put_ability_source(
         pred_ctx,
         state,
         %GameObject{zone: :stack, kind: :ability, stack_data: %{} = sd},
         ctx,
         chars_map
       ) do
    src_oid = Map.get(sd, :source_object_id)

    case resolve_ability_source_chars_and_ctx(state, src_oid, sd, ctx, chars_map) do
      {:ok, src_chars, src_ctx} ->
        pred_ctx
        |> Map.put(:ability_source_chars, src_chars)
        |> Map.put(:ability_source_ctx, src_ctx)

      :error ->
        pred_ctx
    end
  end

  defp maybe_put_ability_source(pred_ctx, _state, _obj, _ctx, _chars_map), do: pred_ctx

  defp resolve_ability_source_chars_and_ctx(state, src_oid, sd, ctx, chars_map) do
    observer = Map.get(ctx, :controller_id)
    src_self = Map.get(ctx, :source_object_id)

    case is_integer(src_oid) and Map.get(state.objects, src_oid) do
      %GameObject{} = src_obj ->
        src_chars = lookup_object_chars!(state, src_oid, chars_map)

        src_ctx =
          Predicate.context_for_object(src_obj, %{
            controller_id: observer,
            source_object_id: src_self,
            in_combat?: in_combat?(state, src_oid),
            attacking?: CombatState.attacking?(state.combat, src_oid)
          })

        {:ok, src_chars, src_ctx}

      _ ->
        lki = (is_integer(src_oid) and Map.get(state.lki, src_oid)) || Map.get(sd, :source_lki)

        case lki do
          %Preme.LKI{characteristics: %Characteristics{} = src_chars} ->
            src_ctx =
              Predicate.context_for_object(lki, %{
                controller_id: observer,
                source_object_id: src_self
              })

            {:ok, src_chars, src_ctx}

          _ ->
            :error
        end
    end
  end

  defp resolve_source_attached_host_oid(state, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    case is_integer(src_oid) and Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield, attached_to: host} when is_integer(host) ->
        host

      %GameObject{zone: :battlefield} ->
        nil

      _ ->
        lki = (is_integer(src_oid) and Map.get(state.lki, src_oid)) || Map.get(ctx, :source_lki)

        case lki do
          %{attached_to: host} when is_integer(host) -> host
          _ -> nil
        end
    end
  end

  defp resolve_source_choices(state, ctx) do
    case Map.get(ctx, :choices) do
      choices when is_map(choices) -> choices
      _ -> lookup_source_object_choices(state, Map.get(ctx, :source_object_id), ctx)
    end
  end

  defp lookup_source_object_choices(state, src_oid, ctx) do
    case lookup_source_obj_or_lki(state, src_oid, ctx) do
      %{choices: choices} when is_map(choices) -> choices
      _ -> %{}
    end
  end

  defp lookup_object_chars!(state, oid, chars_map) do
    case chars_map do
      %{^oid => c} -> c
      _ -> Characteristics.get!(state, oid)
    end
  end

  @doc """
  Returns `true` if every `%Preme.TargetSpec{}` in `specs` can simultaneously
  meet its minimum target count under `ctx` (CR 601.2c, CR 601.2e, CR 603.3d).

  Respects division-clamped bounds (`effective_count_bounds/2`) and slot-level
  group constraints (`:different_controllers`, `:same_zone`). When any spec
  references another slot via `Preme.TargetSpec.references_slot?/1`, performs a
  joint backtracking search across slots in order; otherwise checks each slot
  independently.
  """
  @spec satisfiable?(GameState.t(), [TargetSpec.t()], context(), chars_map()) :: boolean()
  def satisfiable?(state, specs, ctx, chars_map \\ nil)
  def satisfiable?(_state, [], _ctx, _chars_map), do: true

  def satisfiable?(%GameState{} = state, specs, ctx, chars_map) when is_list(specs) do
    cm = chars_map || Characteristics.all(state)

    if Enum.any?(specs, &TargetSpec.references_slot?(&1.filter)) do
      satisfiable_joint?(state, specs, ctx, Map.get(ctx, :chosen_targets, %{}), cm)
    else
      Enum.all?(specs, &satisfiable_independent_spec?(state, &1, ctx, cm))
    end
  end

  defp satisfiable_independent_spec?(state, %TargetSpec{} = spec, ctx, cm) do
    {min_count, max_count} = effective_count_bounds(spec, ctx)

    cond do
      max_count != :infinity and min_count > max_count ->
        false

      min_count == 0 ->
        true

      true ->
        legal = legal_targets(state, spec, ctx, cm)
        max_legal_subset_size(state, spec, legal, cm) >= min_count
    end
  end

  defp satisfiable_joint?(_state, [], _ctx, _chosen, _cm), do: true

  defp satisfiable_joint?(state, [%TargetSpec{} = spec | rest], ctx, chosen, cm) do
    {min_count, max_count} = effective_count_bounds(spec, ctx)

    cond do
      max_count != :infinity and min_count > max_count ->
        false

      min_count == 0 ->
        satisfiable_optional_joint?(state, spec, max_count, rest, ctx, chosen, cm)

      true ->
        satisfiable_required_joint?(state, spec, {min_count, max_count}, rest, ctx, chosen, cm)
    end
  end

  # Try choosing 0 targets first; only search nonzero counts when a downstream
  # slot depends on this slot (e.g., an Aura attached to a target chosen here).
  defp satisfiable_optional_joint?(state, spec, max_count, rest, ctx, chosen, cm) do
    satisfiable_joint?(state, rest, ctx, Map.put(chosen, spec.id, []), cm) or
      (slot_referenced_later?(rest, spec.id) and
         satisfiable_nonzero_joint?(state, spec, max_count, rest, ctx, chosen, cm))
  end

  defp satisfiable_nonzero_joint?(state, spec, max_count, rest, ctx, chosen, cm) do
    legal = legal_targets(state, spec, Map.put(ctx, :chosen_targets, chosen), cm)
    cap = clamp_max_targets(max_count, length(legal))

    cap >= 1 and
      satisfiable_with_any_k?(state, spec, 1..cap, legal, rest, ctx, chosen, cm)
  end

  defp satisfiable_required_joint?(state, spec, {min_count, max_count}, rest, ctx, chosen, cm) do
    legal = legal_targets(state, spec, Map.put(ctx, :chosen_targets, chosen), cm)
    cap = clamp_max_targets(max_count, length(legal))

    cap >= min_count and
      (satisfiable_with_k?(state, spec, min_count, legal, rest, ctx, chosen, cm) or
         (slot_referenced_later?(rest, spec.id) and cap > min_count and
            satisfiable_with_any_k?(
              state,
              spec,
              (min_count + 1)..cap,
              legal,
              rest,
              ctx,
              chosen,
              cm
            )))
  end

  defp slot_referenced_later?(rest, slot_id) do
    slot_set = MapSet.new([slot_id])
    Enum.any?(rest, &TargetSpec.references_slot?(&1.filter, slot_set))
  end

  defp clamp_max_targets(:infinity, legal_count), do: legal_count
  defp clamp_max_targets(max_count, legal_count), do: min(max_count, legal_count)

  defp satisfiable_with_any_k?(state, spec, range, legal, rest, ctx, chosen, cm) do
    Enum.any?(range, &satisfiable_with_k?(state, spec, &1, legal, rest, ctx, chosen, cm))
  end

  defp satisfiable_with_k?(state, spec, k, legal, rest, ctx, chosen, cm) do
    valid_combinations(state, spec, legal, k, cm)
    |> Enum.any?(fn combo ->
      satisfiable_joint?(state, rest, ctx, Map.put(chosen, spec.id, combo), cm)
    end)
  end

  @doc """
  Lazily yields all `k`-element combinations of distinct targets from `legal`
  that satisfy `spec.constraint` (CR 601.2c).

  Returns `[[]]` when `k == 0`, `[]` when `legal` has fewer than `k` entries,
  and a lazy `Stream` otherwise.
  """
  def valid_combinations(_state, _spec, _legal, 0, _cm), do: [[]]

  def valid_combinations(_state, _spec, legal, k, _cm) when length(legal) < k, do: []

  def valid_combinations(state, spec, legal, k, cm) do
    do_valid_combinations(state, spec, legal, k, [], %{}, cm)
  end

  defp do_valid_combinations(_state, _spec, _legal, 0, acc, _used_ctrls, _cm),
    do: [Enum.reverse(acc)]

  defp do_valid_combinations(_, _, legal, k, _, _, _) when length(legal) < k, do: []

  defp do_valid_combinations(state, spec, [head | tail], k, acc, used, cm) do
    Stream.flat_map([true, false], fn
      true ->
        case advance_constraint(state, spec.constraint, head, used, cm) do
          {:ok, next} -> do_valid_combinations(state, spec, tail, k - 1, [head | acc], next, cm)
          :error -> []
        end

      false ->
        do_valid_combinations(state, spec, tail, k, acc, used, cm)
    end)
  end

  @doc """
  Returns `true` if any `%Preme.TargetSpec{}` in `specs` can match an object on
  `:stack` (used during CR 603.3d trigger pre-filtering).
  """
  @spec any_can_target_stack?([TargetSpec.t()]) :: boolean()
  def any_can_target_stack?(specs) when is_list(specs) do
    Enum.any?(specs, fn %TargetSpec{filter: filter} -> Predicate.can_match_stack?(filter) end)
  end

  @doc """
  Validates a player's answer to a `:choose_targets` prompt for a single `spec`
  (CR 115.3, CR 601.2c).

  Accepts either a single unwrapped `target_ref` when `spec.count == 1` and
  `effective_count_bounds(spec, ctx) == {1, 1}`, or a proper list of
  `target_ref`s. Checks effective count bounds, target uniqueness (CR 115.3),
  individual target legality (`valid_target?/5`), and any slot group constraint
  (`:different_controllers`, `:same_zone`).

  Returns `{:ok, targets}` (always a list) or an error tuple such as
  `{:error, {:illegal_target, answer}}`, `{:error, :invalid_target_selection}`,
  `{:error, {:invalid_target_count, min: min, max: max, got: len}}`,
  `{:error, :duplicate_targets_selected}`, `{:error, :illegal_target}`,
  `{:error, :targets_must_have_different_controllers}`, or
  `{:error, :targets_must_share_zone}`.
  """
  @spec validate_slot_selection(GameState.t(), TargetSpec.t(), term(), context(), chars_map()) ::
          {:ok, [TargetSpec.target_ref()]} | {:error, term()}
  def validate_slot_selection(state, spec, answer, ctx, chars_map \\ nil)

  def validate_slot_selection(%GameState{} = state, %TargetSpec{count: 1} = spec, answer, ctx, cm)
      when not is_list(answer) do
    if effective_count_bounds(spec, ctx) == {1, 1} do
      if valid_target?(state, spec, answer, ctx, cm) do
        {:ok, [answer]}
      else
        {:error, {:illegal_target, answer}}
      end
    else
      validate_slot_selection(state, spec, [answer], ctx, cm)
    end
  end

  def validate_slot_selection(%GameState{} = state, %TargetSpec{} = spec, answer, ctx, cm)
      when is_list(answer) do
    if List.improper?(answer) do
      {:error, :invalid_target_selection}
    else
      validate_proper_slot_selection(state, spec, answer, ctx, cm)
    end
  end

  def validate_slot_selection(_state, _spec, _answer, _ctx, _cm) do
    {:error, :invalid_target_selection}
  end

  defp validate_proper_slot_selection(state, spec, answer, ctx, cm) do
    {min_count, max_count} = effective_count_bounds(spec, ctx)
    len = length(answer)
    chars = cm || Characteristics.all(state)

    with :ok <- check_selection_count(len, min_count, max_count),
         :ok <- check_unique_targets(answer, len),
         :ok <- check_all_targets_valid(state, spec, answer, ctx, chars),
         :ok <- check_slot_constraint(state, spec.constraint, answer, chars) do
      {:ok, answer}
    end
  end

  defp check_selection_count(len, min_count, max_count) do
    if len < min_count or (max_count != :infinity and len > max_count) do
      {:error, {:invalid_target_count, min: min_count, max: max_count, got: len}}
    else
      :ok
    end
  end

  # CR 115.3: Same target cannot be chosen more than once for one "target" phrase.
  defp check_unique_targets(answer, len) do
    if length(Enum.uniq(answer)) != len do
      {:error, :duplicate_targets_selected}
    else
      :ok
    end
  end

  defp check_all_targets_valid(state, spec, answer, ctx, chars) do
    if Enum.all?(answer, &valid_target?(state, spec, &1, ctx, chars)) do
      :ok
    else
      {:error, :illegal_target}
    end
  end

  defp check_slot_constraint(state, constraint, answer, chars) do
    if group_valid?(state, constraint, answer, chars) do
      :ok
    else
      case constraint do
        :different_controllers -> {:error, :targets_must_have_different_controllers}
        :same_zone -> {:error, :targets_must_share_zone}
      end
    end
  end

  @doc """
  Performs CR 608.2b resolution revalidation for a spell or ability on `:stack`.

  Revalidates slots in textual `target_specs` order so cross-slot dependency
  filters (`{:attached_to_slot, s}`, `{:controller, {:slot, s}}`) observe only
  surviving `valid_targets` from earlier slots while `{:not_in_slot, s}` keeps
  checking original `chosen_targets`. Also verifies slot group constraints
  against peer last-known information when a peer has left its zone.

  Returns:
    * `:no_targets` — the spell or ability had zero chosen targets (or lacks `stack_data`)
    * `:fizzled` — at least one target was chosen and all are now illegal
    * `{:ok, valid_by_slot, illegal_by_slot}` — at least one target remains legal
  """
  @spec revalidate_targets(GameState.t(), GameObject.t()) ::
          :no_targets
          | :fizzled
          | {:ok, %{optional(atom()) => [TargetSpec.target_ref()]},
             %{optional(atom()) => [TargetSpec.target_ref()]}}
  def revalidate_targets(%GameState{} = state, %GameObject{
        object_id: stack_oid,
        stack_data: %{} = sd
      }) do
    specs = Map.get(sd, :target_specs, [])
    chosen_by_slot = Map.get(sd, :targets, %{})

    if count_targets_by_slot(chosen_by_slot) == 0 do
      :no_targets
    else
      do_revalidate_targets(state, stack_oid, sd, specs, chosen_by_slot)
    end
  end

  def revalidate_targets(_state, _obj), do: :no_targets

  defp do_revalidate_targets(state, stack_oid, sd, specs, chosen_by_slot) do
    chars_map = Characteristics.all(state)

    controller_id =
      Map.get(sd, :controller_id) || Map.fetch!(chars_map, stack_oid).controller_id

    source_oid = Map.get(sd, :source_object_id) || stack_oid

    base_ctx = %{
      controller_id: controller_id,
      stack_object_id: stack_oid,
      source_object_id: source_oid,
      source_entity_id: Map.get(sd, :source_entity_id),
      source_lki: Map.get(sd, :source_lki),
      triggering_player_id: Map.get(sd, :triggering_player_id),
      chosen_targets: chosen_by_slot,
      x_value: Map.get(sd, :x_value)
    }

    # CR 608.2b: Revalidate in textual `specs` order so cross-slot filters such as
    # `{:attached_to_slot, :t1}` see `valid_targets[:t1]` while `{:not_in_slot, :t1}`
    # sees `chosen_targets[:t1]`.
    {valid_by_slot, illegal_by_slot} =
      Enum.reduce(
        specs,
        {%{}, %{}},
        &revalidate_slot(state, &1, chosen_by_slot, base_ctx, chars_map, &2)
      )

    if count_targets_by_slot(valid_by_slot) == 0 do
      :fizzled
    else
      {:ok, valid_by_slot, illegal_by_slot}
    end
  end

  defp revalidate_slot(state, %TargetSpec{id: slot_id} = spec, chosen_by_slot, base_ctx, cm, acc) do
    {v_acc, i_acc} = acc

    case Map.get(chosen_by_slot, slot_id, []) do
      [] ->
        acc

      refs ->
        slot_ctx = Map.put(base_ctx, :valid_targets, v_acc)

        {valid, illegal} =
          Enum.split_with(refs, fn ref ->
            valid_target?(state, spec, ref, slot_ctx, cm) and
              slot_constraint_satisfied_for?(state, spec, ref, refs, cm)
          end)

        next_i = put_if_non_empty(i_acc, slot_id, illegal)
        {Map.put(v_acc, slot_id, valid), next_i}
    end
  end

  defp put_if_non_empty(map, _key, []), do: map
  defp put_if_non_empty(map, key, list), do: Map.put(map, key, list)

  defp count_targets_by_slot(targets_by_slot) do
    targets_by_slot
    |> Map.values()
    |> Enum.map(&length/1)
    |> Enum.sum()
  end

  @doc """
  Returns `true` if `final` changes at least one target of `spec` relative to
  `original` (CR 115.7d–f).

  Undivided slots (`divide: nil`) compare as unordered sets so permuting targets
  does not count as a change; divided slots preserve positional share alignment
  so moving a target to a different position counts as changing it.
  """
  @spec slot_targets_changed?(
          TargetSpec.t(),
          [TargetSpec.target_ref()],
          [TargetSpec.target_ref()]
        ) :: boolean()
  def slot_targets_changed?(%TargetSpec{} = spec, final, original) do
    length(final) != length(original) or
      elem(partition_changed_targets(spec, final, original), 0) != []
  end

  @doc """
  Validates a slot's `final` targets after a partial target change, such as
  choosing new targets for a spell or ability copy (CR 115.7d–e, CR 707.10c).

  Preserves the slot's target count, rejects duplicates (CR 115.3), requires
  every changed target to pass `valid_target?/5` and satisfy `spec.constraint`
  with all other targets in `final`, and ensures unchanged targets still satisfy
  cross-slot predicates referencing slots in `ctx[:changed_slots]`. Unchanged
  targets that were already illegal for unrelated reasons remain permitted.

  Returns `:ok` or an error tuple (`{:invalid_target_count, len}`,
  `{:duplicate_new_target, final}`, `{:illegal_new_target, final}`,
  `{:new_target_breaks_constraint, constraint, final}`, or
  `{:new_target_invalidates_unchanged_target, final}`).
  """
  @spec validate_changed_targets(
          GameState.t(),
          TargetSpec.t(),
          [TargetSpec.target_ref()],
          [TargetSpec.target_ref()],
          context()
        ) :: :ok | {:error, term()}
  def validate_changed_targets(%GameState{} = state, %TargetSpec{} = spec, final, original, ctx) do
    cm = Characteristics.all(state)
    {changed, unchanged} = partition_changed_targets(spec, final, original)

    cond do
      length(final) != length(original) ->
        {:error, {:invalid_target_count, length(final)}}

      Enum.uniq(final) != final ->
        {:error, {:duplicate_new_target, final}}

      not Enum.all?(changed, &valid_target?(state, spec, &1, ctx, cm)) ->
        {:error, {:illegal_new_target, final}}

      not Enum.all?(changed, &slot_constraint_satisfied_for?(state, spec, &1, final, cm)) ->
        {:error, {:new_target_breaks_constraint, spec.constraint, final}}

      not unchanged_cross_slot_refs_valid?(state, spec, unchanged, ctx, cm) ->
        {:error, {:new_target_invalidates_unchanged_target, final}}

      true ->
        :ok
    end
  end

  # CR 115.7d–f: Partition `final` into `{changed, unchanged}` with the exact same rule
  # for both sides: undivided slots are unordered sets (only refs absent from `original`
  # are changed); divided slots preserve positional share alignment.
  defp partition_changed_targets(%TargetSpec{divide: nil}, final, original) do
    orig_set = MapSet.new(original)
    Enum.split_with(final, &(not MapSet.member?(orig_set, &1)))
  end

  defp partition_changed_targets(%TargetSpec{}, final, original) do
    {changed, unchanged} =
      Enum.zip(final, original)
      |> Enum.reduce({[], []}, fn {new_ref, old_ref}, {chg, unchg} ->
        if new_ref == old_ref do
          {chg, [new_ref | unchg]}
        else
          {[new_ref | chg], unchg}
        end
      end)

    {Enum.reverse(changed), Enum.reverse(unchanged)}
  end

  # CR 115.7d–e: If an unchanged target in `spec` depends via `{:attached_to_slot, s}`,
  # `{:not_in_slot, s}`, or `{:controller, {:slot, s}}` on a slot `s` that changed, verify
  # only those cross-slot constraints remain satisfied against the final assignment (leaving
  # any pre-existing unrelated illegality such as hexproof alone per CR 115.7d).
  defp unchanged_cross_slot_refs_valid?(state, spec, unchanged, ctx, cm) do
    changed_slots = Map.get(ctx, :changed_slots, MapSet.new())
    norm_filter = Predicate.normalize(spec.filter)

    if MapSet.size(changed_slots) == 0 or
         not TargetSpec.references_slot?(norm_filter, changed_slots) do
      true
    else
      Enum.all?(
        unchanged,
        &cross_slot_refs_satisfied?(state, norm_filter, &1, ctx, changed_slots, cm)
      )
    end
  end

  defp cross_slot_refs_satisfied?(state, {:and, preds}, ref, ctx, changed, cm)
       when is_list(preds) do
    Enum.all?(preds, &cross_slot_refs_satisfied?(state, &1, ref, ctx, changed, cm))
  end

  defp cross_slot_refs_satisfied?(state, {:not, {:not, inner}}, ref, ctx, changed, cm) do
    cross_slot_refs_satisfied?(state, inner, ref, ctx, changed, cm)
  end

  defp cross_slot_refs_satisfied?(state, {:not, {:or, preds}}, ref, ctx, changed, cm)
       when is_list(preds) do
    Enum.all?(preds, &cross_slot_refs_satisfied?(state, {:not, &1}, ref, ctx, changed, cm))
  end

  defp cross_slot_refs_satisfied?(state, pred, ref, ctx, changed, cm) do
    if TargetSpec.references_slot?(pred, changed) do
      eval_ref_predicate?(state, pred, ref, ctx, changed, cm)
    else
      true
    end
  end

  defp eval_ref_predicate?(_state, {:not_in_slot, s}, ref, ctx, _changed, _cm) do
    not Enum.member?(chosen_slot_targets(ctx, s), ref)
  end

  defp eval_ref_predicate?(state, {:attached_to_slot, s}, ref, ctx, _changed, _cm) do
    attached_to_slot_target?(state, ref, chosen_slot_targets(ctx, s))
  end

  defp eval_ref_predicate?(state, {:controller, {:slot, s}}, ref, ctx, _changed, cm) do
    controlled_by_slot_target?(state, ref, chosen_slot_targets(ctx, s), cm)
  end

  defp eval_ref_predicate?(state, {:and, preds} = pred, ref, ctx, changed, cm)
       when is_list(preds) do
    if TargetSpec.references_slot?(pred, changed) do
      Enum.all?(preds, &eval_ref_predicate?(state, &1, ref, ctx, changed, cm))
    else
      matches_non_slot_predicate?(state, pred, ref, ctx, cm)
    end
  end

  defp eval_ref_predicate?(state, {:or, preds} = pred, ref, ctx, changed, cm)
       when is_list(preds) do
    if TargetSpec.references_slot?(pred, changed) do
      Enum.any?(preds, &eval_ref_predicate?(state, &1, ref, ctx, changed, cm))
    else
      matches_non_slot_predicate?(state, pred, ref, ctx, cm)
    end
  end

  defp eval_ref_predicate?(state, {:not, inner} = pred, ref, ctx, changed, cm) do
    if TargetSpec.references_slot?(inner, changed) do
      not eval_ref_predicate?(state, inner, ref, ctx, changed, cm)
    else
      matches_non_slot_predicate?(state, pred, ref, ctx, cm)
    end
  end

  defp eval_ref_predicate?(state, other, ref, ctx, _changed, cm) do
    matches_non_slot_predicate?(state, other, ref, ctx, cm)
  end

  defp matches_non_slot_predicate?(state, pred, {:object, oid}, ctx, cm) when is_integer(oid) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{} = obj} ->
        chars = lookup_object_chars!(state, oid, cm)
        pred_ctx = build_object_predicate_context(state, oid, obj, ctx, cm)
        Predicate.matches_object?(chars, Predicate.normalize(pred), pred_ctx)

      :error ->
        false
    end
  end

  defp matches_non_slot_predicate?(state, pred, {:player, pid}, ctx, cm) do
    matches_player_filter?(state, pred, pid, ctx, cm)
  end

  defp matches_non_slot_predicate?(_state, _pred, _other, _ctx, _cm), do: false

  defp chosen_slot_targets(ctx, slot_id) do
    ctx |> Map.get(:chosen_targets, %{}) |> Map.get(slot_id, []) |> List.wrap()
  end

  defp attached_to_slot_target?(state, {:object, oid}, slot_targets) do
    case Map.get(state.objects, oid) do
      %GameObject{attached_to: att} when is_integer(att) ->
        Enum.member?(slot_targets, {:object, att})

      _ ->
        false
    end
  end

  defp attached_to_slot_target?(_state, _ref, _slot_targets), do: false

  defp controlled_by_slot_target?(state, {:object, oid}, slot_targets, cm) do
    ctrl = lookup_controller_id(state, oid, cm)
    not is_nil(ctrl) and Enum.member?(slot_targets, {:player, ctrl})
  end

  defp controlled_by_slot_target?(_state, _ref, _slot_targets, _cm), do: false

  defp lookup_controller_id(state, oid, cm) do
    case cm do
      %{^oid => %{controller_id: c}} -> c
      _ -> fetch_controller_id(state, oid)
    end
  end

  defp fetch_controller_id(state, oid) do
    case Characteristics.get(state, oid) do
      {:ok, %{controller_id: c}} -> c
      _ -> nil
    end
  end

  @doc """
  Builds `:retarget_stack_object` prompt options for changing all targets of
  `target_stack_oid` (`:change_all` mode; CR 115.7a, CR 115.8).

  Verifies that a complete legal retarget assignment exists (performing a joint
  search when any active slot references another slot) and attaches
  `:kept_division` share lists to divided slots. Returns `{:ok, options}` or
  `:no_other_legal_targets` (in which case targets remain unchanged with no
  prompt, even if an original target is already illegal).
  """
  @spec build_retarget_options(GameState.t(), GameObject.object_id()) ::
          {:ok, map()} | :no_other_legal_targets
  def build_retarget_options(%GameState{} = state, target_stack_oid) do
    case Map.get(state.objects, target_stack_oid) do
      %GameObject{zone: :stack, stack_data: %{} = sd} = stack_obj ->
        do_build_retarget_options(state, target_stack_oid, stack_obj, sd)

      _ ->
        :no_other_legal_targets
    end
  end

  defp do_build_retarget_options(state, target_stack_oid, stack_obj, sd) do
    chars_map = Characteristics.all(state)
    {target_ctx, target_ctrl} = retarget_target_ctx(state, stack_obj, chars_map)
    chosen_by_slot = Map.get(sd, :targets, %{})
    active_slots = active_target_slots(Map.get(sd, :target_specs, []), chosen_by_slot)

    slots =
      state
      |> enumerate_relaxed_slots(active_slots, target_ctx, chars_map, include_current?: false)
      |> Enum.map(fn slot ->
        Map.put(
          slot,
          :kept_division,
          slot_kept_division(Map.get(sd, :divisions), slot.slot_id, slot.current)
        )
      end)

    if can_change_all_slots?(state, slots, active_slots, target_ctx, chosen_by_slot, chars_map) do
      {:ok,
       %{
         stack_object_id: target_stack_oid,
         controller_id: target_ctrl,
         mode: :change_all,
         slots: slots,
         chosen_modes: Map.get(sd, :chosen_modes, []),
         mode_slots: Map.get(sd, :mode_slots),
         face_slots: Map.get(sd, :face_slots)
       }}
    else
      :no_other_legal_targets
    end
  end

  defp active_target_slots(specs, chosen_by_slot) do
    Enum.flat_map(specs, fn %TargetSpec{id: sid} = spec ->
      case Map.get(chosen_by_slot, sid, []) do
        [] -> []
        current -> [{spec, current}]
      end
    end)
  end

  defp can_change_all_slots?(_state, [], _active_slots, _target_ctx, _chosen_by_slot, _chars_map),
    do: false

  defp can_change_all_slots?(state, slots, active_slots, target_ctx, chosen_by_slot, chars_map) do
    if Enum.any?(active_slots, fn {spec, _} -> TargetSpec.references_slot?(spec.filter) end) do
      has_valid_joint_retarget?(state, active_slots, target_ctx, chosen_by_slot, chars_map)
    else
      Enum.all?(slots, fn s ->
        has_valid_retarget?(state, s.spec, s.current, s.legal_targets, chars_map)
      end)
    end
  end

  @doc """
  Enumerates per-slot candidate targets for `:retarget_stack_object`
  (`include_current?: false`) and `:choose_new_targets` (`include_current?: true`)
  prompts (CR 115.7a, CR 115.7d–e, CR 707.10c).

  When any active slot references another slot, relaxes `:not_in_slot` while
  advertising all upstream slot candidates to `:attached_to_slot` and
  `{:controller, {:slot, _}}` so swaps and jointly retargeted dependent slots
  appear in the returned `:legal_targets` and `:other_legal_targets` lists.
  """
  @spec enumerate_relaxed_slots(
          GameState.t(),
          [{TargetSpec.t(), [TargetSpec.target_ref()]}],
          context(),
          %{optional(GameObject.object_id()) => Characteristics.t()},
          keyword()
        ) :: [map()]
  def enumerate_relaxed_slots(
        %GameState{} = state,
        active_slots,
        target_ctx,
        chars_map,
        opts \\ []
      ) do
    include_current? = Keyword.get(opts, :include_current?, false)

    has_cross_slot? =
      Enum.any?(active_slots, fn {spec, _} -> TargetSpec.references_slot?(spec.filter) end)

    {slots, _acc_candidates} =
      Enum.map_reduce(active_slots, %{}, fn {%TargetSpec{id: sid} = spec, current}, acc ->
        slot_ctx = relaxed_slot_ctx(target_ctx, acc, has_cross_slot?)
        legal = legal_targets(state, spec, slot_ctx, chars_map)

        entry = %{
          slot_id: sid,
          spec: spec,
          current: current,
          legal_targets: legal,
          other_legal_targets: Enum.reject(legal, &(&1 in current))
        }

        next_acc =
          maybe_record_upstream_candidates(
            acc,
            active_slots,
            sid,
            legal,
            current,
            include_current?
          )

        {entry, next_acc}
      end)

    slots
  end

  defp relaxed_slot_ctx(target_ctx, acc, true) do
    # Relax `:not_in_slot` (`chosen_targets: %{}`) while advertising all
    # candidate targets of upstream slots to `:attached_to_slot` and
    # `{:controller, {:slot, _}}` (`valid_targets: acc`).
    target_ctx
    |> Map.put(:chosen_targets, %{})
    |> Map.put(:valid_targets, acc)
  end

  defp relaxed_slot_ctx(target_ctx, _acc, false), do: target_ctx

  defp maybe_record_upstream_candidates(acc, active_slots, sid, legal, current, include_current?) do
    if slot_has_downstream_dependents?(active_slots, sid) do
      cands =
        if include_current?,
          do: Enum.uniq(legal ++ current),
          else: Enum.reject(legal, &(&1 in current))

      Map.put(acc, sid, cands)
    else
      acc
    end
  end

  defp slot_has_downstream_dependents?(active_slots, sid) do
    Enum.any?(active_slots, fn {s, _} -> filter_depends_on_slot_candidates?(s.filter, sid) end)
  end

  defp filter_depends_on_slot_candidates?({:attached_to_slot, s}, sid), do: s == sid
  defp filter_depends_on_slot_candidates?({:controller, {:slot, s}}, sid), do: s == sid

  defp filter_depends_on_slot_candidates?({comb, preds}, sid)
       when comb in [:and, :or] and is_list(preds),
       do: Enum.any?(preds, &filter_depends_on_slot_candidates?(&1, sid))

  defp filter_depends_on_slot_candidates?({:not, inner}, sid),
    do: filter_depends_on_slot_candidates?(inner, sid)

  defp filter_depends_on_slot_candidates?(_, _), do: false

  # CR 115.7a / CR 115.8: Jointly searches for a complete changed target assignment across all
  # active slots when any slot filter references another slot (`:not_in_slot` / `:attached_to_slot`).
  defp has_valid_joint_retarget?(state, active_slots, target_ctx, chosen_by_slot, chars_map) do
    active_ids = Enum.map(active_slots, fn {%TargetSpec{id: sid}, _} -> sid end)
    base_map = Map.drop(chosen_by_slot, active_ids)

    do_has_valid_joint_retarget?(
      state,
      active_slots,
      active_slots,
      target_ctx,
      base_map,
      chars_map
    )
  end

  defp do_has_valid_joint_retarget?(state, [], all_active, target_ctx, proposed_map, chars_map) do
    final_ctx = Map.put(target_ctx, :chosen_targets, proposed_map)

    Enum.all?(all_active, fn {%TargetSpec{id: sid} = spec, _old} ->
      refs = Map.get(proposed_map, sid, [])
      Enum.all?(refs, &valid_target?(state, spec, &1, final_ctx, chars_map))
    end)
  end

  defp do_has_valid_joint_retarget?(
         state,
         [{%TargetSpec{id: sid} = spec, old_refs} | rest],
         all_active,
         target_ctx,
         acc_map,
         chars_map
       ) do
    slot_ctx = Map.put(target_ctx, :chosen_targets, acc_map)
    legal = legal_targets(state, spec, slot_ctx, chars_map)
    # CR 115.7a / CR 115.7f: Every target in a single slot (divided or undivided) must be
    # replaced with a target outside the old set; equal divided shares cannot merely be swapped.
    initial_used_refs = Map.new(old_refs, &{&1, true})
    search = %{state: state, spec: spec, legal: legal, cm: chars_map}

    any_valid_retarget_list?(search, old_refs, initial_used_refs, %{}, [], fn new_refs ->
      do_has_valid_joint_retarget?(
        state,
        rest,
        all_active,
        target_ctx,
        Map.put(acc_map, sid, new_refs),
        chars_map
      )
    end)
  end

  defp any_valid_retarget_list?(_search, [], _used_refs, _used_ctrls, acc_new, check_fn),
    do: check_fn.(Enum.reverse(acc_new))

  defp any_valid_retarget_list?(
         %{state: state, spec: spec, legal: legal, cm: cm} = search,
         [old_r | rest],
         used_refs,
         used_ctrls,
         acc_new,
         check_fn
       ) do
    Enum.any?(legal, fn cand ->
      case advance_retarget_candidate(
             state,
             spec.constraint,
             old_r,
             cand,
             used_refs,
             used_ctrls,
             cm
           ) do
        {:ok, next_ctrls} ->
          any_valid_retarget_list?(
            search,
            rest,
            Map.put(used_refs, cand, true),
            next_ctrls,
            [cand | acc_new],
            check_fn
          )

        :error ->
          false
      end
    end)
  end

  # CR 115.7a / CR 115.7f: Checks whether a valid full-slot retarget exists where every new
  # target is outside the old set, all chosen targets are distinct, and any slot constraint
  # (e.g. `:different_controllers`, `:same_zone`) is satisfied.
  defp has_valid_retarget?(state, spec, current, legal, chars_map) do
    initial_used_refs = Map.new(current, &{&1, true})

    do_has_valid_retarget?(state, spec, current, legal, initial_used_refs, %{}, chars_map)
  end

  defp do_has_valid_retarget?(_state, _spec, [], _legal, _used_refs, _used_ctrls, _chars_map),
    do: true

  defp do_has_valid_retarget?(
         state,
         spec,
         [old_r | rest],
         legal,
         used_refs,
         used_ctrls,
         chars_map
       ) do
    Enum.any?(legal, fn cand ->
      case advance_retarget_candidate(
             state,
             spec.constraint,
             old_r,
             cand,
             used_refs,
             used_ctrls,
             chars_map
           ) do
        {:ok, next_ctrls} ->
          do_has_valid_retarget?(
            state,
            spec,
            rest,
            legal,
            Map.put(used_refs, cand, true),
            next_ctrls,
            chars_map
          )

        :error ->
          false
      end
    end)
  end

  defp advance_retarget_candidate(state, constraint, old_r, cand, used_refs, used_keys, cm) do
    if cand == old_r or Map.has_key?(used_refs, cand) do
      :error
    else
      advance_constraint(state, constraint, cand, used_keys, cm)
    end
  end

  defp advance_constraint(_, nil, _, used, _), do: {:ok, used}

  defp advance_constraint(state, constraint, cand, used, cm) do
    TargetGroup.advance(constraint, group_key(state, constraint, cand, cm), used)
  end

  @doc """
  Validates a `:retarget_stack_object` (`:change_all`) answer for
  `target_stack_oid` (CR 115.7a, CR 115.8).

  Expects a flat proper list of replacement `target_ref`s concatenated in active
  slot order. Rejects `:keep`, wrong target counts, duplicate targets within a
  slot, any target still present in its slot's original set (CR 115.7f), targets
  illegal under the stack object's controller/modes/filters, and slot constraint
  violations.

  Returns `{:ok, new_targets_by_slot, truly_new_refs, target_controller_id}` on
  success — where `truly_new_refs` omits objects/players already targeted by the
  stack object before retargeting (CR 603.2e) — or `{:error, reason}`.
  """
  @spec validate_retarget(GameState.t(), GameObject.object_id(), term()) ::
          {:ok, map(), [TargetSpec.target_ref()], Player.id()} | {:error, term()}
  def validate_retarget(%GameState{}, _target_stack_oid, :keep) do
    {:error, :must_change_target}
  end

  def validate_retarget(%GameState{} = state, target_stack_oid, answer) when is_list(answer) do
    if List.improper?(answer) do
      {:error, :invalid_retarget_answer}
    else
      do_validate_retarget(state, target_stack_oid, answer)
    end
  end

  def validate_retarget(_state, _target_stack_oid, _answer) do
    {:error, :invalid_retarget_answer}
  end

  defp do_validate_retarget(state, target_stack_oid, answer) do
    case Map.get(state.objects, target_stack_oid) do
      %GameObject{zone: :stack, stack_data: %{} = sd} = stack_obj ->
        validate_retarget_for_stack_object(state, stack_obj, sd, answer)

      _ ->
        {:error, :target_not_on_stack}
    end
  end

  defp validate_retarget_for_stack_object(state, stack_obj, sd, answer) do
    chars_map = Characteristics.all(state)
    {target_ctx, target_ctrl} = retarget_target_ctx(state, stack_obj, chars_map)
    chosen_by_slot = Map.get(sd, :targets, %{})
    active_slots = active_target_slots(Map.get(sd, :target_specs, []), chosen_by_slot)
    expected_count = active_slots |> Enum.map(fn {_spec, refs} -> length(refs) end) |> Enum.sum()

    if length(answer) != expected_count do
      {:error, {:invalid_retarget_count, expected: expected_count, got: length(answer)}}
    else
      validate_retarget_answer_slots(
        state,
        active_slots,
        answer,
        target_ctx,
        chars_map,
        chosen_by_slot,
        target_ctrl
      )
    end
  end

  defp validate_retarget_answer_slots(
         state,
         active_slots,
         answer,
         target_ctx,
         chars_map,
         chosen_by_slot,
         target_ctrl
       ) do
    old_ref_set = chosen_by_slot |> Map.values() |> List.flatten() |> MapSet.new()
    proposed_map = build_proposed_retarget_map(active_slots, chosen_by_slot, answer)
    joint_target_ctx = Map.put(target_ctx, :chosen_targets, proposed_map)

    case validate_retarget_slots(
           state,
           active_slots,
           answer,
           joint_target_ctx,
           chars_map,
           chosen_by_slot,
           [],
           target_ctrl
         ) do
      {:ok, new_map, all_new_refs, ctrl} ->
        # CR 603.2e: Objects already targeted by this stack object do not "become"
        # targeted again when targets are swapped or partially reassigned.
        truly_new_refs = Enum.reject(all_new_refs, &MapSet.member?(old_ref_set, &1))
        {:ok, new_map, truly_new_refs, ctrl}

      {:error, _} = err ->
        err
    end
  end

  defp build_proposed_retarget_map(active_slots, chosen_by_slot, answer) do
    {proposed_map, []} =
      Enum.reduce(active_slots, {chosen_by_slot, answer}, fn {%TargetSpec{id: sid}, old_refs},
                                                             {m, rem} ->
        {slot_new_refs, rest_rem} = Enum.split(rem, length(old_refs))
        {Map.put(m, sid, slot_new_refs), rest_rem}
      end)

    proposed_map
  end

  defp validate_retarget_slots(
         _state,
         [],
         [],
         _target_ctx,
         _chars_map,
         new_map,
         newly_targeted,
         target_ctrl
       ) do
    {:ok, new_map, Enum.uniq(Enum.reverse(newly_targeted)), target_ctrl}
  end

  defp validate_retarget_slots(
         state,
         [{%TargetSpec{id: sid} = spec, old_refs} | rest_slots],
         remaining_answer,
         target_ctx,
         chars_map,
         acc_map,
         acc_new,
         target_ctrl
       ) do
    {slot_new_refs, rest_answer} = Enum.split(remaining_answer, length(old_refs))

    with :ok <-
           validate_single_retarget_slot(
             state,
             spec,
             old_refs,
             slot_new_refs,
             target_ctx,
             chars_map
           ) do
      next_map = Map.put(acc_map, sid, slot_new_refs)

      validate_retarget_slots(
        state,
        rest_slots,
        rest_answer,
        target_ctx,
        chars_map,
        next_map,
        Enum.reverse(slot_new_refs) ++ acc_new,
        target_ctrl
      )
    end
  end

  defp validate_single_retarget_slot(state, spec, old_refs, slot_new_refs, target_ctx, chars_map) do
    cond do
      Enum.uniq(slot_new_refs) != slot_new_refs ->
        {:error, :duplicate_new_target}

      any_target_unchanged?(spec, old_refs, slot_new_refs) ->
        {:error, :must_change_target}

      not Enum.all?(slot_new_refs, &valid_target?(state, spec, &1, target_ctx, chars_map)) ->
        {:error, {:illegal_new_target, slot_new_refs}}

      true ->
        check_retarget_slot_constraint(state, spec.constraint, slot_new_refs, chars_map)
    end
  end

  # CR 115.7a / CR 115.7f: Every target in the slot (divided or undivided) must be replaced
  # by a target outside the original set; equal divided shares cannot merely be swapped.
  defp any_target_unchanged?(_spec, old_refs, slot_new_refs) do
    Enum.any?(slot_new_refs, &(&1 in old_refs))
  end

  defp check_retarget_slot_constraint(state, constraint, refs, cm) do
    if group_valid?(state, constraint, refs, cm),
      do: :ok,
      else: {:error, {:new_target_breaks_constraint, constraint}}
  end

  defp retarget_target_ctx(
         state,
         %GameObject{object_id: stack_oid, kind: kind, stack_data: sd},
         chars_map
       ) do
    target_ctrl = Map.get(sd, :controller_id) || Map.fetch!(chars_map, stack_oid).controller_id
    source_oid = Map.get(sd, :source_object_id) || stack_oid
    source_lki = Map.get(sd, :source_lki)

    source_chars =
      resolve_retarget_source_chars(state, kind, stack_oid, source_oid, source_lki, chars_map)

    ctx = %{
      controller_id: target_ctrl,
      stack_object_id: stack_oid,
      source_object_id: source_oid,
      source_entity_id: Map.get(sd, :source_entity_id),
      source_lki: source_lki,
      source_chars: source_chars,
      triggering_player_id: Map.get(sd, :triggering_player_id),
      x_value: Map.get(sd, :x_value)
    }

    {ctx, target_ctrl}
  end

  defp resolve_retarget_source_chars(
         state,
         :ability,
         _stack_oid,
         source_oid,
         source_lki,
         chars_map
       ) do
    if is_integer(source_oid) and Map.has_key?(chars_map, source_oid) do
      Map.fetch!(chars_map, source_oid)
    else
      case fetch_lki_characteristics(state, source_oid, %{source_lki: source_lki}) do
        {:ok, chars, _lki} -> chars
        :error -> nil
      end
    end
  end

  defp resolve_retarget_source_chars(
         _state,
         _kind,
         stack_oid,
         _source_oid,
         _source_lki,
         chars_map
       ) do
    Map.get(chars_map, stack_oid)
  end

  # CR 115.6 / CR 115.9a: Total originally chosen targets on a stack object.
  defp single_target?(%GameObject{zone: :stack, stack_data: %{targets: targets}})
       when is_map(targets) do
    total =
      targets
      |> Map.values()
      |> Enum.map(&length/1)
      |> Enum.sum()

    total == 1
  end

  defp single_target?(_), do: false

  defp group_key(state, :same_zone, ref, _), do: ref_zone(state, ref)
  defp group_key(state, :different_controllers, ref, cm), do: ref_controller(state, ref, cm)

  defp peer_key(state, :same_zone, ref, _), do: ref_zone_with_lki(state, ref)

  defp peer_key(state, :different_controllers, ref, cm),
    do: ref_controller_with_lki(state, ref, cm)

  defp group_valid?(_, nil, _, _), do: true

  defp group_valid?(state, constraint, refs, cm) do
    group_capacity(state, constraint, refs, cm) == length(refs)
  end

  defp group_capacity(state, constraint, refs, cm) do
    TargetGroup.maximum(constraint, Enum.map(refs, &group_key(state, constraint, &1, cm)))
  end

  defp ref_zone(state, {:object, oid}) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: zone} -> zone
      _ -> nil
    end
  end

  defp ref_zone(_state, _other), do: nil

  defp ref_zone_with_lki(state, {:object, oid}) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: zone} ->
        zone

      _ ->
        case Map.get(state.lki, oid) do
          %{zone: zone} -> zone
          _ -> nil
        end
    end
  end

  defp ref_zone_with_lki(_state, _other), do: nil

  # CR 608.2b: Check slot group constraints against peers' live zone/controller,
  # falling back to last-known information for peers that have left their zone.
  defp slot_constraint_satisfied_for?(_state, %TargetSpec{constraint: nil}, _ref, _refs, _cm),
    do: true

  defp slot_constraint_satisfied_for?(state, %TargetSpec{constraint: constraint}, ref, refs, cm) do
    key = group_key(state, constraint, ref, cm)
    peers = for other <- refs, other != ref, do: peer_key(state, constraint, other, cm)
    TargetGroup.survives?(constraint, key, peers)
  end

  defp ref_controller(_state, {:player, pid}, _chars_map), do: pid

  defp ref_controller(state, {:object, oid}, chars_map) do
    case chars_map do
      %{^oid => %Characteristics{controller_id: ctrl}} ->
        ctrl

      _ ->
        case Characteristics.get(state, oid) do
          {:ok, %Characteristics{controller_id: ctrl}} -> ctrl
          _ -> nil
        end
    end
  end

  defp ref_controller(_state, _other, _chars_map), do: nil

  defp ref_controller_with_lki(state, {:object, oid} = ref, chars_map) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} ->
        ref_controller(state, ref, chars_map)

      _ ->
        case Map.get(state.lki, oid) do
          %{controller_id: ctrl} when not is_nil(ctrl) -> ctrl
          _ -> ref_controller(state, ref, chars_map)
        end
    end
  end

  defp ref_controller_with_lki(state, ref, chars_map), do: ref_controller(state, ref, chars_map)

  @doc """
  Returns effective `{min_count, max_count}` target bounds for `spec` under `ctx`
  (CR 601.2d, CR 107.1c).

  When `spec.divide` is set, clamps `max_count` to `divide_total(spec, ctx)` so
  each chosen target can receive at least 1, while preserving `spec`'s declared
  `min_count` (producing `min > max` when `divide_total < min_count`, which
  causes `satisfiable?/4` and `validate_slot_selection/5` to reject the slot).
  """
  @spec effective_count_bounds(TargetSpec.t(), context()) ::
          {non_neg_integer(), non_neg_integer() | :infinity}
  def effective_count_bounds(%TargetSpec{divide: nil} = spec, _ctx) do
    TargetSpec.count_bounds(spec)
  end

  def effective_count_bounds(%TargetSpec{} = spec, ctx) do
    {min_c, max_c} = TargetSpec.count_bounds(spec)
    total = divide_total(spec, ctx)

    {min_c, clamp_max_targets(max_c, total)}
  end

  @doc """
  Computes concrete `{min_targets, max_targets}` non-negative integer bounds for
  prompting `spec` given `legal` targets and remaining `rest_specs` (CR 115.3,
  CR 601.2c–d).

  Clamps the upper bound to the largest legal subset satisfying `spec.constraint`
  (never returning `:infinity`). When any spec in `rest_specs` references
  `spec.id`, tightens both bounds inward to counts for which `rest_specs` remain
  satisfiable.
  """
  @spec prompt_count_bounds(
          GameState.t(),
          TargetSpec.t(),
          [TargetSpec.target_ref()],
          context(),
          [TargetSpec.t()],
          chars_map()
        ) :: {non_neg_integer(), non_neg_integer()}
  def prompt_count_bounds(
        %GameState{} = state,
        %TargetSpec{} = spec,
        legal,
        ctx,
        rest_specs \\ [],
        chars_map \\ nil
      )
      when is_list(legal) and is_list(rest_specs) do
    {min_c, max_c} = effective_count_bounds(spec, ctx)
    chars = chars_map || Characteristics.all(state)
    max_legal = max_legal_subset_size(state, spec, legal, chars)
    clamped_max = clamp_max_targets(max_c, max_legal)

    cond do
      min_c > clamped_max ->
        {clamped_max, clamped_max}

      rest_specs != [] and slot_referenced_later?(rest_specs, spec.id) ->
        tighten_cross_slot_bounds(
          state,
          spec,
          {min_c, clamped_max},
          legal,
          rest_specs,
          ctx,
          chars
        )

      true ->
        {min_c, clamped_max}
    end
  end

  defp max_legal_subset_size(_, %{constraint: nil}, legal, _), do: length(legal)

  defp max_legal_subset_size(state, %{constraint: constraint}, legal, cm),
    do: group_capacity(state, constraint, legal, cm)

  # Scan inward from `min_c` and `max_c` to find the tightest satisfiable endpoints.
  defp tighten_cross_slot_bounds(state, spec, {min_c, max_c}, legal, rest_specs, ctx, chars) do
    chosen = Map.get(ctx, :chosen_targets, %{})
    sat? = fn k -> satisfiable_with_k?(state, spec, k, legal, rest_specs, ctx, chosen, chars) end
    eff_min = Enum.find(min_c..max_c, sat?) || min_c
    eff_max = Enum.find(max_c..eff_min//-1, sat?) || eff_min
    {eff_min, eff_max}
  end

  @doc """
  Resolves `spec.divide` under `ctx` (CR 601.2d).

  Returns the literal positive integer when `spec.divide` is an integer,
  `ctx[:x_value] || 0` when `spec.divide == :x`, and `0` otherwise.
  """
  @spec divide_total(TargetSpec.t(), context()) :: non_neg_integer()
  def divide_total(%TargetSpec{divide: n}, _ctx) when is_integer(n) and n > 0, do: n
  def divide_total(%TargetSpec{divide: :x}, ctx), do: Map.get(ctx, :x_value) || 0
  def divide_total(_spec, _ctx), do: 0

  @doc """
  Validates a `:divide_among_targets` answer (`%{target_ref => pos_integer()}`)
  against `chosen_targets` and `total` (CR 601.2d).

  Delegates to `Preme.Division.validate/3`.
  """
  @spec validate_division([TargetSpec.target_ref()], pos_integer(), term()) ::
          {:ok, %{TargetSpec.target_ref() => pos_integer()}} | {:error, term()}
  defdelegate validate_division(chosen_targets, total, answer), to: Preme.Division, as: :validate

  @doc """
  Extracts the kept positional division shares for `slot_id` in the order of
  `current`, or `nil` when `slot_id` has no valid positive-integer division
  (CR 115.7f).
  """
  @spec slot_kept_division(map() | nil, TargetSpec.slot_id(), term()) :: [pos_integer()] | nil
  def slot_kept_division(divisions, slot_id, current)
      when is_map(divisions) and is_list(current) and current != [] do
    if List.improper?(current),
      do: nil,
      else: extract_slot_shares(Map.get(divisions, slot_id), current)
  end

  def slot_kept_division(_divisions, _slot_id, _current), do: nil

  defp extract_slot_shares(slot_div, current)
       when is_map(slot_div) and map_size(slot_div) > 0 do
    shares = Enum.map(current, &Map.get(slot_div, &1))
    if Enum.all?(shares, &(is_integer(&1) and &1 > 0)), do: shares, else: nil
  end

  defp extract_slot_shares(_slot_div, _current), do: nil

  @doc """
  Remaps divided amounts positionally from `old_targets` to `new_targets` when a
  spell or ability is retargeted, preserving each slot's share distribution
  (CR 115.7f).

  Leaves a slot's division map unchanged if its target counts differ.
  """
  @spec remap_divisions(map() | nil, map(), map()) :: map()
  def remap_divisions(nil, _old_targets, _new_targets), do: %{}
  def remap_divisions(divs, _old_targets, _new_targets) when map_size(divs) == 0, do: %{}

  def remap_divisions(divs, old_targets, new_targets) when is_map(divs) do
    Map.new(divs, fn {slot_id, old_div} ->
      old_refs = Map.get(old_targets, slot_id, [])
      new_refs = Map.get(new_targets, slot_id, [])
      {slot_id, remap_slot_division(old_div, old_refs, new_refs)}
    end)
  end

  defp remap_slot_division(old_div, old_refs, new_refs) do
    if length(old_refs) == length(new_refs) do
      remap_positional_division(old_div, old_refs, new_refs)
    else
      old_div
    end
  end

  defp remap_positional_division(old_div, old_refs, new_refs) do
    old_refs
    |> Enum.zip(new_refs)
    |> Enum.reduce(%{}, fn {old_ref, new_ref}, acc ->
      case Map.fetch(old_div, old_ref) do
        {:ok, amt} -> Map.put(acc, new_ref, amt)
        :error -> acc
      end
    end)
  end
end
