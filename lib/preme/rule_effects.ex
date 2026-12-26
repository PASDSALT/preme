defmodule Preme.RuleEffects.SpecialRules do
  @moduledoc """
  Sub-struct embedded in `%Preme.RuleEffects{special_rules: ...}` grouping specialized
  combat restrictions, block-capacity modifiers, and keyword/special-action cost and
  timing rules so the top-level `%Preme.RuleEffects{}` struct remains compact.
  """

  alias Preme.GameObject

  @typedoc """
  Specialized CR 613.11 rule-effect aggregates.

  * `:cant_attack_alone`, `:cant_block_alone` — attacker/blocker object IDs that cannot
    attack or block without at least one other creature.
  * `:max_one_blocker` — attacker object IDs that can be blocked by at most one creature.
  * `:extra_blocks` — map of blocker object ID to additional attackers it may block
    (`non_neg_integer()` or `:infinity`).
  * `:morph_cost_increases` — global mana cost increases applied to morph/megamorph
    turn-face-up costs.
  * `:foretell_cost_reductions` — per-player mana reductions for the `{2}` foretell
    exile action.
  * `:foretell_any_turn` — players allowed to foretell cards on any player's turn.
  * `:ability_cost_reductions` — mana reductions keyed by
    `{:cycling | :ninjutsu | :buyback | :dash, player_id | :all}`.
  * `:cant_attack_player` — map of attacker object ID to forbidden defending player IDs.
  * `:cant_attack_planeswalkers_of` — map of attacker object ID to player IDs whose
    planeswalkers it cannot attack.
  """
  @type t :: %__MODULE__{
          cant_attack_alone: MapSet.t(GameObject.object_id()),
          cant_block_alone: MapSet.t(GameObject.object_id()),
          max_one_blocker: MapSet.t(GameObject.object_id()),
          extra_blocks: %{optional(GameObject.object_id()) => non_neg_integer() | :infinity},
          morph_cost_increases: [Preme.ManaCost.normalized()],
          foretell_cost_reductions: %{optional(term()) => [Preme.ManaCost.normalized()]},
          foretell_any_turn: MapSet.t(term()),
          ability_cost_reductions: %{
            optional({:cycling | :ninjutsu | :buyback | :dash, term()}) => [
              Preme.ManaCost.normalized()
            ]
          },
          cant_attack_player: %{optional(GameObject.object_id()) => MapSet.t(term())},
          cant_attack_planeswalkers_of: %{optional(GameObject.object_id()) => MapSet.t(term())}
        }

  defstruct extra_blocks: %{},
            cant_attack_alone: MapSet.new(),
            cant_block_alone: MapSet.new(),
            max_one_blocker: MapSet.new(),
            morph_cost_increases: [],
            foretell_cost_reductions: %{},
            foretell_any_turn: MapSet.new(),
            ability_cost_reductions: %{},
            cant_attack_player: %{},
            cant_attack_planeswalkers_of: %{}
end

defmodule Preme.RuleEffects do
  @moduledoc """
  Typed container for CR 613.10 (player-affecting) and CR 613.11 (game-rule-modifying)
  continuous effects evaluated once per `Preme.Layers.evaluate_snapshot/1` pass.

  When no static or floating rule effects are active, `Preme.Layers` returns `empty/0`
  directly in O(1). Callers query combat restrictions and requirements, player keywords
  and win/loss/life/hand-size rules, spell and ability cost/timing/play permissions,
  counterability and regeneration locks, and top-of-library visibility through the helper
  functions in this module.
  """

  alias Preme.GameObject
  alias Preme.Predicate
  alias Preme.Predicate.Facts
  alias Preme.Zones

  alias Preme.RuleEffects.SpecialRules

  @typedoc """
  Aggregated CR 613.10 and CR 613.11 rule effects for a single game state snapshot.

  Groups include:

  * Combat attack/block restrictions and requirements (`:cant_attack`, `:cant_block`,
    `:must_attack`, `:must_attack_player`, `:must_be_blocked`, `:cant_be_blocked_by`,
    `:can_block_shadow_as_shadow`, `:can_block_shadow_ignore`, `:can_block_only`,
    `:cant_block_attackers`, `:cant_block_objects`, `:ignored_landwalks`).
  * Player properties and game-rule limits (`:player_keywords`, `:cant_lose`, `:cant_win`,
    `:cant_gain_life`, `:no_max_hand_size`, `:extra_land_plays`, `:cant_cycle`,
    `:top_of_library_viewers`).
  * Casting, activation, untap, and resolution modifiers (`:cost_modifiers`,
    `:alt_cost_permissions`, `:play_permissions`, `:conditional_flash`,
    `:mana_of_any_type_spells`, `:blocked_non_mana_names`, `:doesnt_untap_in_untap_step`,
    `:cant_be_countered_ids`, `:cant_be_countered_filters`, `:cant_be_regenerated`).
  * `:special_rules` — embedded `t:Preme.RuleEffects.SpecialRules.t/0` sub-struct.
  """
  @type t :: %__MODULE__{
          cant_attack: MapSet.t(GameObject.object_id()),
          cant_block: MapSet.t(GameObject.object_id()),
          must_attack: MapSet.t(GameObject.object_id()),
          must_attack_player: %{optional(GameObject.object_id()) => MapSet.t(term())},
          must_be_blocked: %{optional(GameObject.object_id()) => pos_integer()},
          cant_be_blocked_by: %{optional(GameObject.object_id()) => [map()]},
          can_block_shadow_as_shadow: MapSet.t(GameObject.object_id()),
          can_block_shadow_ignore: MapSet.t(GameObject.object_id()),
          can_block_only: %{optional(GameObject.object_id()) => [map()]},
          cant_block_attackers: %{optional(GameObject.object_id()) => [map()]},
          cant_block_objects: %{
            optional(GameObject.object_id()) => MapSet.t(GameObject.object_id())
          },
          player_keywords: %{optional(term()) => MapSet.t(atom() | {:protection, Predicate.t()})},
          cost_modifiers: [map()],
          alt_cost_permissions: [map()],
          play_permissions: [map()],
          cant_lose: MapSet.t(term()),
          cant_win: MapSet.t(term()),
          cant_gain_life: MapSet.t(term()),
          doesnt_untap_in_untap_step: MapSet.t(GameObject.object_id()),
          no_max_hand_size: MapSet.t(term()),
          blocked_non_mana_names: MapSet.t(String.t()),
          extra_land_plays: %{optional(term()) => non_neg_integer()},
          conditional_flash: [map()],
          cant_be_countered_ids: MapSet.t(GameObject.object_id()),
          cant_be_countered_filters: [map()],
          top_of_library_viewers: %{optional(term()) => MapSet.t(term())},
          mana_of_any_type_spells: [map()],
          ignored_landwalks: MapSet.t(atom()),
          cant_cycle: MapSet.t(term()),
          cant_be_regenerated: MapSet.t(GameObject.object_id()),
          special_rules: SpecialRules.t()
        }

  defstruct cant_attack: MapSet.new(),
            cant_block: MapSet.new(),
            must_attack: MapSet.new(),
            must_attack_player: %{},
            must_be_blocked: %{},
            cant_be_blocked_by: %{},
            can_block_shadow_as_shadow: MapSet.new(),
            can_block_shadow_ignore: MapSet.new(),
            can_block_only: %{},
            cant_block_attackers: %{},
            cant_block_objects: %{},
            player_keywords: %{},
            cost_modifiers: [],
            alt_cost_permissions: [],
            play_permissions: [],
            cant_lose: MapSet.new(),
            cant_win: MapSet.new(),
            cant_gain_life: MapSet.new(),
            doesnt_untap_in_untap_step: MapSet.new(),
            no_max_hand_size: MapSet.new(),
            blocked_non_mana_names: MapSet.new(),
            extra_land_plays: %{},
            conditional_flash: [],
            cant_be_countered_ids: MapSet.new(),
            cant_be_countered_filters: [],
            top_of_library_viewers: %{},
            mana_of_any_type_spells: [],
            ignored_landwalks: MapSet.new(),
            cant_cycle: MapSet.new(),
            cant_be_regenerated: MapSet.new(),
            special_rules: %SpecialRules{}

  @doc "Returns the constant empty `%Preme.RuleEffects{}`."
  @spec empty() :: t()
  def empty, do: %__MODULE__{}

  @doc "CR 508.1c / CR 613.11: Returns `false` if a rule effect forbids `object_id` from attacking."
  @spec can_attack?(t(), GameObject.object_id()) :: boolean()
  def can_attack?(%__MODULE__{cant_attack: set}, object_id) do
    not MapSet.member?(set, object_id)
  end

  @doc """
  CR 508.1b / CR 508.1c / CR 613.11: Returns `false` if a per-player or
  per-planeswalker-controller attack restriction forbids `attacker_id` from
  attacking `target`.
  """
  @spec can_attack_target?(
          t(),
          GameObject.object_id(),
          {:player, term()} | {:object, GameObject.object_id()},
          map()
        ) :: boolean()
  def can_attack_target?(
        %__MODULE__{special_rules: %SpecialRules{cant_attack_player: map}},
        attacker_id,
        {:player, pid},
        _chars_map
      ) do
    not MapSet.member?(Map.get(map, attacker_id, MapSet.new()), pid)
  end

  def can_attack_target?(
        %__MODULE__{special_rules: %SpecialRules{cant_attack_planeswalkers_of: map}},
        attacker_id,
        {:object, pw_oid},
        chars_map
      ) do
    case Map.get(chars_map, pw_oid) do
      %{controller_id: pw_ctrl} ->
        not MapSet.member?(Map.get(map, attacker_id, MapSet.new()), pw_ctrl)

      _ ->
        true
    end
  end

  def can_attack_target?(_rules, _attacker_id, _target, _chars_map), do: true

  @doc "CR 508.1d / CR 613.11: Returns `true` if a rule effect requires `object_id` to attack if able."
  @spec must_attack?(t(), GameObject.object_id()) :: boolean()
  def must_attack?(%__MODULE__{must_attack: set}, object_id) do
    MapSet.member?(set, object_id)
  end

  @doc "CR 508.1d / CR 702.141a: Returns the set of players `object_id` must attack this turn if able."
  @spec must_attack_players(t(), GameObject.object_id()) :: MapSet.t(term())
  def must_attack_players(%__MODULE__{must_attack_player: map}, object_id) do
    Map.get(map, object_id, MapSet.new())
  end

  @doc """
  Returns `true` if player `pid` has keyword entry `kw` (such as `:hexproof`, `:shroud`,
  or `{:protection, pred}`) from a CR 613.10 player-affecting continuous effect
  (CR 702.11c).
  """
  @spec player_has_keyword?(t(), term(), atom()) :: boolean()
  def player_has_keyword?(%__MODULE__{player_keywords: map}, pid, kw) do
    case Map.get(map, pid) do
      nil -> false
      set -> MapSet.member?(set, kw)
    end
  end

  @doc "CR 702.14: Returns `true` if a rule effect causes creatures with `kw` to be blocked as though they didn't have it."
  @spec landwalk_ignored?(t(), atom()) :: boolean()
  def landwalk_ignored?(%__MODULE__{ignored_landwalks: set}, kw) do
    MapSet.member?(set, kw)
  end

  @doc "CR 509.1b / CR 613.11: Returns `true` if `id` can be blocked by at most one creature."
  @spec max_one_blocker?(t(), GameObject.object_id()) :: boolean()
  def max_one_blocker?(%__MODULE__{special_rules: %{max_one_blocker: set}}, id),
    do: MapSet.member?(set, id)

  @doc "CR 701.19c / CR 613.11: Returns `true` if a rule effect forbids `object_id` from being regenerated."
  @spec cant_be_regenerated?(t(), GameObject.object_id()) :: boolean()
  def cant_be_regenerated?(%__MODULE__{cant_be_regenerated: set}, object_id) do
    MapSet.member?(set, object_id)
  end

  @doc "CR 702.29 / CR 613.11: Returns `false` if a rule effect prevents `player_id` from cycling cards."
  @spec can_cycle?(t(), term()) :: boolean()
  def can_cycle?(%__MODULE__{cant_cycle: set}, player_id) do
    not MapSet.member?(set, player_id)
  end

  @doc """
  CR 702.29a / CR 118.7a–d: Applies all cycling cost reductions controlled by `player_id`
  to `cost`, reducing matching colored or colorless mana first and excess generic mana.

  Must be called after CR 601.2b X and hybrid mana choices are resolved.
  """
  @spec apply_cycling_cost_reductions(t(), term(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_cycling_cost_reductions(
        %__MODULE__{special_rules: %SpecialRules{ability_cost_reductions: map}},
        player_id,
        cost
      )
      when is_map(cost) do
    case Map.get(map, {:cycling, player_id}, []) do
      [] ->
        cost

      reductions ->
        Enum.reduce(reductions, cost, fn red, acc ->
          Preme.ManaCost.subtract(acc, red, true)
        end)
    end
  end

  @doc """
  CR 702.49a / CR 118.7a–d: Applies all ninjutsu cost reductions controlled by `player_id`
  to `cost` via `Preme.ManaCost.apply_reduction/2` (reducing generic mana unless a
  colored/colorless reduction is present).

  Must be called after CR 601.2b X and hybrid mana choices are resolved.
  """
  @spec apply_ninjutsu_cost_reductions(t(), term(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_ninjutsu_cost_reductions(
        %__MODULE__{special_rules: %SpecialRules{ability_cost_reductions: map}},
        player_id,
        cost
      )
      when is_map(cost) do
    Enum.reduce(
      Map.get(map, {:ninjutsu, player_id}, []),
      cost,
      &Preme.ManaCost.apply_reduction(&2, &1)
    )
  end

  @doc """
  CR 509.1a / CR 509.1g: Returns the maximum number of attackers `blocker_id` may
  block (`1` by default, `1 + extra` for additive additional-block effects, or `:infinity`).
  """
  @spec max_blocks(t(), GameObject.object_id()) :: pos_integer() | :infinity
  def max_blocks(%__MODULE__{special_rules: %SpecialRules{extra_blocks: map}}, blocker_id) do
    case Map.get(map, blocker_id, 0) do
      :infinity -> :infinity
      n when is_integer(n) and n > 0 -> 1 + n
      _ -> 1
    end
  end

  @doc """
  CR 702.27a / CR 118.7: Applies all global buyback cost reductions (`{:buyback, :all}`)
  to `cost` via `Preme.ManaCost.apply_reduction/2`.
  """
  @spec apply_buyback_cost_reductions(t(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_buyback_cost_reductions(
        %__MODULE__{special_rules: %SpecialRules{ability_cost_reductions: map}},
        cost
      )
      when is_map(cost) do
    Enum.reduce(Map.get(map, {:buyback, :all}, []), cost, &Preme.ManaCost.apply_reduction(&2, &1))
  end

  @doc """
  CR 702.109a / CR 118.7: Applies all dash cost reductions controlled by `player_id`
  to `cost` via `Preme.ManaCost.apply_reduction/2`.
  """
  @spec apply_dash_cost_reductions(t(), term(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_dash_cost_reductions(
        %__MODULE__{special_rules: %SpecialRules{ability_cost_reductions: map}},
        player_id,
        cost
      )
      when is_map(cost) do
    Enum.reduce(
      Map.get(map, {:dash, player_id}, []),
      cost,
      &Preme.ManaCost.apply_reduction(&2, &1)
    )
  end

  @doc """
  CR 702.37b / CR 702.37e: Applies global morph/megamorph cost increases from
  other permanents to a morph or megamorph mana cost (never to disguise or `{3}` cast).
  """
  @spec apply_morph_cost_increases(t(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_morph_cost_increases(
        %__MODULE__{special_rules: %SpecialRules{morph_cost_increases: []}},
        cost
      )
      when is_map(cost),
      do: cost

  def apply_morph_cost_increases(
        %__MODULE__{special_rules: %SpecialRules{morph_cost_increases: increases}},
        cost
      )
      when is_map(cost) do
    Enum.reduce(increases, cost, &Preme.ManaCost.merge(&2, &1))
  end

  @doc """
  CR 702.143a: Applies foretell special-action cost reductions controlled by `player_id`
  to the `{2}` exile cost (floored at `{0}`).
  """
  @spec apply_foretell_cost_reductions(t(), term(), Preme.ManaCost.normalized()) ::
          Preme.ManaCost.normalized()
  def apply_foretell_cost_reductions(
        %__MODULE__{special_rules: %SpecialRules{foretell_cost_reductions: map}},
        player_id,
        cost
      )
      when is_map(cost) do
    Enum.reduce(Map.get(map, player_id, []), cost, &Preme.ManaCost.apply_reduction(&2, &1))
  end

  @doc """
  CR 702.143a: True if `player_id` controls an effect allowing foretelling on any player's turn.
  """
  @spec can_foretell_any_turn?(t(), term()) :: boolean()
  def can_foretell_any_turn?(
        %__MODULE__{special_rules: %SpecialRules{foretell_any_turn: set}},
        player_id
      ) do
    MapSet.member?(set, player_id)
  end

  @doc "CR 509.1b / CR 613.11: Returns `false` if a rule effect forbids `object_id` from blocking."
  @spec can_block?(t(), GameObject.object_id()) :: boolean()
  def can_block?(%__MODULE__{cant_block: set}, object_id) do
    not MapSet.member?(set, object_id)
  end

  @doc "CR 702.28b / CR 609.4: Returns `true` if `blocker_id` can block shadow attackers as though it had shadow."
  @spec can_block_shadow_as_shadow?(t(), GameObject.object_id()) :: boolean()
  def can_block_shadow_as_shadow?(%__MODULE__{can_block_shadow_as_shadow: set}, blocker_id) do
    MapSet.member?(set, blocker_id)
  end

  @doc "CR 702.28b / CR 609.4: Returns `true` if `blocker_id` can block shadow attackers as though they didn't have shadow."
  @spec can_block_shadow_ignore?(t(), GameObject.object_id()) :: boolean()
  def can_block_shadow_ignore?(%__MODULE__{can_block_shadow_ignore: set}, blocker_id) do
    MapSet.member?(set, blocker_id)
  end

  @doc """
  CR 509.1b / CR 613.11: Returns `false` if any blocker-side restriction (`can_block_only`,
  `cant_block_attackers`, or `cant_block_objects`) on `blocker_id` forbids blocking
  `attacker_id` (with `attacker_chars` and `attacker_ctx`).
  """
  @spec blocker_can_block_attacker?(
          t(),
          GameObject.object_id(),
          GameObject.object_id(),
          map(),
          map(),
          map(),
          Preme.GameState.t() | nil
        ) ::
          boolean()
  def blocker_can_block_attacker?(
        %__MODULE__{
          can_block_only: only_map,
          cant_block_attackers: cant_map,
          cant_block_objects: obj_map
        },
        blocker_id,
        attacker_id,
        attacker_chars,
        attacker_ctx,
        chars_map \\ %{},
        state \\ nil
      ) do
    blocked_by_obj? =
      case Map.get(obj_map, blocker_id) do
        nil -> false
        set -> MapSet.member?(set, attacker_id)
      end

    only_ok? =
      case Map.get(only_map, blocker_id) do
        nil ->
          true

        restrictions ->
          Enum.all?(
            restrictions,
            &block_restriction_matches?(
              &1,
              attacker_id,
              attacker_chars,
              attacker_ctx,
              chars_map,
              state
            )
          )
      end

    cant_ok? =
      case Map.get(cant_map, blocker_id) do
        nil ->
          true

        restrictions ->
          not Enum.any?(
            restrictions,
            &block_restriction_matches?(
              &1,
              attacker_id,
              attacker_chars,
              attacker_ctx,
              chars_map,
              state
            )
          )
      end

    not blocked_by_obj? and only_ok? and cant_ok?
  end

  @doc """
  CR 509.1b / CR 613.11: Returns `false` if any attacker-side evasion restriction in
  `cant_be_blocked_by` on `attacker_id` forbids a blocker with `blocker_chars` and
  `blocker_ctx` from blocking it.

  Supplies the restriction source's post-layer power (or LKI if departed) and
  source-relative facts through `Preme.Predicate.Facts` when `state` is provided.
  For blocker-side restrictions, see `blocker_can_block_attacker?/7`.
  """
  @spec can_block_attacker?(
          t(),
          GameObject.object_id(),
          GameObject.object_id(),
          map(),
          map(),
          map(),
          Preme.GameState.t() | nil
        ) ::
          boolean()
  def can_block_attacker?(
        %__MODULE__{cant_be_blocked_by: map},
        attacker_id,
        blocker_id,
        blocker_chars,
        blocker_ctx,
        chars_map \\ %{},
        state \\ nil
      ) do
    case Map.get(map, attacker_id) do
      nil ->
        true

      restrictions ->
        not Enum.any?(
          restrictions,
          &block_restriction_matches?(
            &1,
            blocker_id,
            blocker_chars,
            blocker_ctx,
            chars_map,
            state
          )
        )
    end
  end

  defp block_restriction_matches?(
         %{pred: pred, controller_id: ctrl, source_object_id: src},
         target_oid,
         target_chars,
         fallback_ctx,
         chars_map,
         state
       ) do
    ctx =
      case {state, is_struct(state, Preme.GameState) && Map.get(state.objects, target_oid)} do
        {%Preme.GameState{}, %GameObject{} = target_obj} ->
          state
          |> Facts.live(
            chars_map:
              if(is_map(chars_map) and map_size(chars_map) > 0, do: chars_map, else: :none),
            controller_id: ctrl,
            source_object_id: src
          )
          |> Facts.object_context(target_obj)

        _ ->
          src_power =
            case Map.get(chars_map || %{}, src) do
              %{power: p} when is_integer(p) -> p
              %{} -> 0
              _ -> nil
            end

          fallback_ctx
          |> Map.put(:controller_id, ctrl)
          |> Map.put(:source_object_id, src)
          |> Map.put(:source_power, src_power)
      end

    Predicate.matches_object?(target_chars, Predicate.normalize(pred), ctx)
  end

  @doc """
  CR 601.3 / CR 305.2: Returns all active `play_permissions` allowing `player_id` to
  play or cast `obj` (with `chars`) from its current zone in `state`.

  Filters by allowed players, `:only_on_your_turn?`, supported `:from` zones
  (`:your_graveyard`, `:graveyard`, `:exile`, `:your_top_of_library`), and either locked
  `:affected` object IDs or the permission's object predicate `:filter`.
  """
  @spec matching_play_permissions(t(), map(), term(), GameObject.t(), map()) :: [map()]
  def matching_play_permissions(%__MODULE__{play_permissions: []}, _state, _pid, _obj, _chars),
    do: []

  def matching_play_permissions(
        %__MODULE__{play_permissions: perms},
        state,
        player_id,
        %GameObject{} = obj,
        chars
      ) do
    Enum.filter(perms, fn perm ->
      MapSet.member?(perm.players, player_id) and
        (not Map.get(perm, :only_on_your_turn?, false) or state.active_player_id == player_id) and
        permission_zone_matches?(Map.get(perm, :from), obj, state, player_id) and
        permission_filter_matches?(state, perm, obj, chars)
    end)
  end

  defp permission_zone_matches?(
         :your_graveyard,
         %GameObject{zone: {:graveyard, owner}},
         _state,
         pid
       ),
       do: owner == pid

  defp permission_zone_matches?(:graveyard, %GameObject{zone: zone}, _state, _pid),
    do: Zones.zone_kind(zone) == :graveyard

  defp permission_zone_matches?(:exile, %GameObject{zone: :exile}, _state, _pid), do: true

  defp permission_zone_matches?(
         :your_top_of_library,
         %GameObject{object_id: oid, zone: {:library, owner}},
         state,
         pid
       ) do
    owner == pid and List.first(Zones.ids(state, {:library, pid})) == oid
  end

  defp permission_zone_matches?(_, _, _, _), do: false

  defp permission_filter_matches?(
         _state,
         %{filter: :affected} = perm,
         %GameObject{object_id: oid},
         _chars
       ) do
    oid in Map.get(perm, :affected_object_ids, [])
  end

  defp permission_filter_matches?(state, perm, obj, chars) do
    filter = Map.get(perm, :filter, :any)

    state
    |> Facts.live(
      chars_map: :none,
      controller_id: perm.controller_id,
      source_object_id: perm.source_object_id,
      source_power: :unavailable
    )
    |> Facts.matches_object?(obj, chars, filter)
  end

  @doc "CR 104.3e / CR 101.2: Returns `true` if `pid` cannot lose the game."
  @spec cant_lose?(t(), term()) :: boolean()
  def cant_lose?(%__MODULE__{cant_lose: set}, pid), do: MapSet.member?(set, pid)

  @doc "CR 104.2b / CR 101.2: Returns `true` if `pid` cannot win the game via effects."
  @spec cant_win?(t(), term()) :: boolean()
  def cant_win?(%__MODULE__{cant_win: set}, pid), do: MapSet.member?(set, pid)

  @doc "CR 119.7: Returns `true` if `pid` is allowed to gain life."
  @spec can_gain_life?(t(), term()) :: boolean()
  def can_gain_life?(%__MODULE__{cant_gain_life: set}, pid), do: not MapSet.member?(set, pid)

  @doc """
  CR 119.7: Returns `true` if `p1` (at `life1`) and `p2` (at `life2`) can exchange
  life totals. If the exchange would raise either player's life total while that player
  can't gain life, the exchange does not happen.
  """
  @spec can_exchange_life?(t(), {term(), integer()}, {term(), integer()}) :: boolean()
  def can_exchange_life?(%__MODULE__{} = rules, {p1, life1}, {p2, life2})
      when is_integer(life1) and is_integer(life2) do
    (life2 <= life1 or can_gain_life?(rules, p1)) and
      (life1 <= life2 or can_gain_life?(rules, p2))
  end

  @doc "CR 502.3: Returns `false` if `object_id` doesn't untap during its controller's untap step."
  @spec can_untap_in_untap_step?(t(), GameObject.object_id()) :: boolean()
  def can_untap_in_untap_step?(%__MODULE__{doesnt_untap_in_untap_step: set}, object_id) do
    not MapSet.member?(set, object_id)
  end

  @doc "CR 402.2 / CR 514.1: Returns `true` if `pid` has no maximum hand size."
  @spec no_max_hand_size?(t(), term()) :: boolean()
  def no_max_hand_size?(%__MODULE__{no_max_hand_size: set}, pid), do: MapSet.member?(set, pid)

  @doc "CR 602.5 / CR 605.1a: Returns `true` if non-mana activated abilities of sources named `name` (or any of `names`) are blocked."
  @spec non_mana_name_blocked?(t(), String.t() | [String.t() | nil] | nil) :: boolean()
  def non_mana_name_blocked?(%__MODULE__{blocked_non_mana_names: set}, names)
      when is_list(names) do
    Enum.any?(names, fn n -> is_binary(n) and n != "" and MapSet.member?(set, n) end)
  end

  def non_mana_name_blocked?(%__MODULE__{blocked_non_mana_names: set}, name)
      when is_binary(name) and name != "" do
    MapSet.member?(set, name)
  end

  def non_mana_name_blocked?(_, _), do: false

  @doc "CR 509.1c: Returns the number of must-be-blocked requirements on `attacker_id`."
  @spec must_be_blocked_count(t(), GameObject.object_id()) :: non_neg_integer()
  def must_be_blocked_count(%__MODULE__{must_be_blocked: map}, attacker_id) do
    Map.get(map, attacker_id, 0)
  end

  @doc "CR 305.2: Returns extra land plays granted to `pid` by continuous effects."
  @spec extra_land_plays(t(), term()) :: non_neg_integer()
  def extra_land_plays(%__MODULE__{extra_land_plays: map}, pid), do: Map.get(map, pid, 0)

  @doc "CR 601.3b / CR 702.8a: Returns `true` if `player_id` may cast `obj` as though it had flash."
  @spec has_conditional_flash?(t(), Preme.GameState.t(), term(), GameObject.t(), map()) ::
          boolean()
  def has_conditional_flash?(%__MODULE__{} = rules, state, player_id, obj, chars) do
    matching_conditional_flash_sources(rules, state, player_id, obj, chars) != []
  end

  @doc """
  CR 601.3b / CR 702.8a: Returns all active external flash-permission sources
  allowing `player_id` to cast `obj` (with `chars`) as though it had flash.
  """
  @spec matching_conditional_flash_sources(
          t(),
          Preme.GameState.t(),
          term(),
          GameObject.t(),
          map()
        ) :: [map()]
  def matching_conditional_flash_sources(
        %__MODULE__{conditional_flash: []},
        _state,
        _pid,
        _obj,
        _chars
      ),
      do: []

  def matching_conditional_flash_sources(
        %__MODULE__{conditional_flash: entries},
        state,
        player_id,
        obj,
        chars
      ) do
    entries
    |> Enum.filter(fn entry ->
      # Evaluate pre-cast cards as if on `:stack` so spell-oriented filters match.
      MapSet.member?(entry.players, player_id) and
        state
        |> Facts.stack_preview(
          controller_id: entry.controller_id,
          source_object_id: entry.source_object_id,
          kind: :card
        )
        |> Facts.matches_object?(obj, chars, Map.get(entry, :filter, :any))
    end)
    |> Enum.map(fn entry ->
      %{
        object_id: entry.source_object_id,
        entity_id: Map.get(entry, :source_entity_id),
        name: Map.get(entry, :source_name)
      }
    end)
    |> Enum.uniq_by(& &1.object_id)
  end

  @doc "CR 101.2 / CR 614.17c: Returns `true` if stack object `obj` cannot be countered."
  @spec cant_be_countered?(t(), Preme.GameState.t(), GameObject.t(), map()) :: boolean()
  def cant_be_countered?(
        %__MODULE__{cant_be_countered_ids: ids, cant_be_countered_filters: filters},
        state,
        %GameObject{object_id: oid} = obj,
        chars
      ) do
    MapSet.member?(ids, oid) or
      Enum.any?(filters, fn entry ->
        state
        |> Facts.live(
          chars_map: :none,
          controller_id: entry.controller_id,
          source_object_id: entry.source_object_id,
          source_power: :unavailable
        )
        |> Facts.matches_object?(obj, chars, entry.filter)
      end)
  end

  @doc "CR 401.5: Returns the set of players allowed to look at the top card of `owner_pid`'s library."
  @spec top_of_library_viewers(t(), term()) :: MapSet.t(term())
  def top_of_library_viewers(%__MODULE__{top_of_library_viewers: map}, owner_pid) do
    Map.get(map, owner_pid, MapSet.new())
  end

  @doc "CR 118.14 / CR 609.4b: Returns `true` if `player_id` may spend mana of any type to cast `obj`."
  @spec mana_of_any_type_for_spell?(t(), Preme.GameState.t(), term(), GameObject.t(), map()) ::
          boolean()
  def mana_of_any_type_for_spell?(
        %__MODULE__{mana_of_any_type_spells: []},
        _state,
        _pid,
        _obj,
        _chars
      ),
      do: false

  def mana_of_any_type_for_spell?(
        %__MODULE__{mana_of_any_type_spells: entries},
        state,
        player_id,
        obj,
        chars
      ) do
    Enum.any?(entries, fn entry ->
      # Evaluate pre-cast cards as if on `:stack` so spell-oriented filters match.
      MapSet.member?(entry.players, player_id) and
        state
        |> Facts.stack_preview(
          controller_id: entry.controller_id,
          source_object_id: entry.source_object_id,
          kind: :card
        )
        |> Facts.matches_object?(obj, chars, entry.filter)
    end)
  end
end
