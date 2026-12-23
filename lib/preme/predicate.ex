defmodule Preme.Predicate do
  @moduledoc """
  Unified pure predicate AST and matcher shared across targeting, continuous
  effects, static abilities, Aura attachment checks, trigger filters,
  intervening-`if` checks, and zone or library searches.

  Predicates are pure data terms (no function callbacks) evaluated against
  effective `%Preme.Characteristics{}` (or layer working-state maps, always
  reading candidate controller strictly from `chars.controller_id`) together with
  an evaluation `t:context/0` carrying object identity, zone, kind, combat,
  turn-history, and target-slot metadata. Subtypes stay `String.t()` and colors
  use the closed five-color atom set (`:white`, `:blue`, `:black`, `:red`,
  `:green`), avoiding dynamic atom creation.

  Enforces core object-classification rules including CR 109.2 (`:permanent`
  matches only `:battlefield`), CR 111.6 (`:token` / `:nontoken`), CR 108.2b
  (`:card`), and CR 112.1 / CR 112.1a (`:spell` matches only `:stack` objects
  with `kind in [:card, :copy]`, never abilities). Normalization and evaluation
  are implemented by `Preme.Predicate.Match`.
  """

  alias Preme.CardDefinition
  alias Preme.GameObject
  alias Preme.LKI
  alias Preme.ManaCost
  alias Preme.Player
  alias Preme.Predicate.Match

  @typedoc """
  Evaluation context paired with effective characteristics when matching a
  predicate against an object or player.

  Carries observer/source fields (`:controller_id`, `:source_object_id`,
  `:source_entity_id`, `:source_power`, `:x_value`, `:choices`), candidate
  object metadata (`:object_id`, `:entity_id`, `:owner_id`, `:zone`, `:kind`,
  `:token?`, `:tapped?`, `:face_down?`, `:attached_to`, `:attached_to_source?`,
  `:counters`, `:base`, `:stack_data`), combat and turn-history flags,
  target-slot maps (`:chosen_targets`, `:valid_targets`, `:targets`), and
  stack-ability source context (`:ability_source_chars`, `:ability_source_ctx`).
  """
  @type context :: %{
          optional(:controller_id) => Player.id() | nil,
          optional(:owner_id) => Player.id() | nil,
          optional(:source_object_id) => GameObject.object_id() | nil,
          optional(:source_entity_id) => non_neg_integer() | nil,
          optional(:source_power) => integer() | nil,
          optional(:object_id) => GameObject.object_id() | nil,
          optional(:entity_id) => non_neg_integer() | nil,
          optional(:zone) => atom() | tuple() | nil,
          optional(:kind) => atom() | nil,
          optional(:token?) => boolean(),
          optional(:attached_to_source?) => boolean(),
          optional(:attached_to) => GameObject.object_id() | nil,
          optional(:tapped?) => boolean(),
          optional(:in_combat?) => boolean(),
          optional(:attacking?) => boolean(),
          optional(:triggering_player_id) => Player.id() | nil,
          optional(:counters) => %{optional(String.t()) => pos_integer()},
          optional(:dealt_damage_by_self_this_turn?) => boolean(),
          optional(:damage_pairs) => MapSet.t(),
          optional(:put_in_graveyard_this_turn?) => boolean(),
          optional(:single_target?) => boolean(),
          optional(:x_value) => non_neg_integer() | nil,
          optional(:combat_damage_to_players) => MapSet.t(),
          optional(:entered_turn) => non_neg_integer(),
          optional(:turn_number) => non_neg_integer(),
          optional(:blocking?) => boolean(),
          optional(:chosen_targets) => map(),
          optional(:valid_targets) => map(),
          optional(:targets) => map(),
          optional(:resolved_objects) => map(),
          optional(:choices) => map(),
          optional(:cast_from_own_hand?) => boolean(),
          optional(:origin_zone) => atom() | nil,
          optional(:spells_cast) => list(),
          optional(:face_down?) => boolean(),
          optional(:base) => CardDefinition.t() | nil,
          optional(:stack_data) => map() | nil,
          optional(:ability_source_chars) => map() | nil,
          optional(:ability_source_ctx) => context() | nil
        }

  @typedoc "Numeric comparison operator for power, toughness, and mana-value predicates."
  @type cmp_op :: :eq | :neq | :lt | :lte | :gt | :gte

  @typedoc "Declarative predicate AST evaluated against objects or players."
  @type t ::
          :any
          | :any_target
          | :self
          | :other
          | :attached
          | :permanent
          | :permanent_card
          | :nonland_permanent
          | :suspended_card
          | :spell
          | :activated_ability
          | :triggered_ability
          | {:source_matches, t()}
          | :cast_spell
          | :cast_from_own_hand
          | {:first_spell_cast_this_turn, :any | :exile}
          | :stack_object
          | :face_down
          | :has_adventure
          | :single_target
          | :tapped
          | :creature_spell
          | :noncreature_spell
          | :player
          | :opponent
          | :controller
          | :token
          | :nontoken
          | :card
          | :attacking
          | :attacking_or_blocking
          | :dealt_damage_by_self_this_turn
          | :was_dealt_damage
          | :put_in_graveyard_this_turn
          | :controller_dealt_combat_damage_by_self_this_turn
          | {:in_zone, :battlefield | :graveyard | :your_graveyard | :your_hand | :exile}
          | {:owner, :you | :opponent}
          | {:targets_object, :self}
          | {:name, String.t()}
          | {:not_in_slot, Preme.TargetSpec.slot_id()}
          | {:attached_to_slot, Preme.TargetSpec.slot_id()}
          | {:type, CardDefinition.card_type()}
          | {:subtype, String.t() | {:chosen, :creature_type}}
          | {:supertype, CardDefinition.supertype()}
          | {:color, ManaCost.card_color() | {:chosen, :color}}
          | {:keyword, atom()}
          | {:has_counter, String.t()}
          | {:mana_value_eq, non_neg_integer() | :x}
          | {:mana_value_cmp, cmp_op(), non_neg_integer() | :x | {:source_stat, :power}}
          | {:controller,
             :you
             | :opponent
             | :triggering_player
             | {:player, term()}
             | {:slot, Preme.TargetSpec.slot_id()}}
          | {:stat_cmp, :power, :lt, {:source_stat, :power}}
          | {:stat_cmp, :power | :toughness, cmp_op(), integer()}
          | {:and, [t()]}
          | {:or, [t()]}
          | {:not, t()}

  @doc """
  Builds the object facts shared by all filters. Only the caller knows the
  source, chosen values and targets, and whether to evaluate a hypothetical
  stack object. Never evaluate layers here, since layers also use this path.
  """
  def context_for_object(state, obj, caller) do
    oid = Map.get(obj, :object_id)
    src = Map.get(caller, :source_object_id)
    history = state.turn_history

    {attacking, blocking} =
      case obj do
        %LKI{} ->
          {obj.attacking?, obj.blocking?}

        _ ->
          {Preme.CombatState.attacking?(state.combat, oid),
           Preme.CombatState.blocking?(state.combat, oid)}
      end

    kind = Map.get(caller, :kind, Map.get(obj, :kind))
    stack = Map.get(obj, :stack_data)
    host = if src, do: Preme.ObjectInfo.host_id(state, src)

    Map.merge(caller, %{
      object_id: oid,
      entity_id: Map.get(obj, :entity_id),
      owner_id: Map.get(obj, :owner_id),
      zone: Map.get(caller, :zone, Map.get(obj, :zone)),
      kind: kind,
      token?: kind == :token,
      tapped?: Map.get(obj, :tapped?, false),
      face_down?: Map.get(obj, :face_down?, false),
      base: effective_copy_base_for_ctx(obj),
      stack_data: stack,
      attached_to: Map.get(obj, :attached_to),
      counters: Map.get(obj, :counters, %{}),
      attacking?: attacking,
      blocking?: blocking,
      in_combat?: attacking or blocking,
      attached_to_source?: host != nil and host == oid,
      turn_number: state.turn_number,
      entered_turn: Map.get(obj, :entered_turn),
      damage_pairs: history.damage_dealt_this_turn,
      combat_damage_to_players: history.combat_damage_to_players,
      dealt_damage_by_self_this_turn?:
        Preme.TurnHistory.dealt_damage_this_turn?(history, src, oid),
      put_in_graveyard_this_turn?: Preme.TurnHistory.put_in_graveyard_this_turn?(history, oid),
      spells_cast: history.spells_cast,
      cast_from_own_hand?: Map.get(stack || %{}, :cast_from_own_hand?, false),
      origin_zone: Map.get(stack || %{}, :origin_zone),
      single_target?: single_target?(stack)
    })
  end

  defp single_target?(%{targets: targets}) when is_map(targets),
    do: Enum.reduce(targets, 0, fn {_, refs}, n -> n + length(refs) end) == 1

  defp single_target?(_), do: false

  @doc """
  Idempotently normalizes predicate shorthands into canonical `t:t/0` AST nodes
  (`normalize(normalize(p)) == normalize(p)`).
  """
  @spec normalize(term()) :: term()
  defdelegate normalize(term), to: Match

  @doc """
  Returns `true` when `predicate` syntactically names at most one live object,
  so an optional action gated by it offers a binary choice rather than picking
  from a pool of objects (CR 603.5, CR 608.2d).

  Matches `:self` (this permanent, card, Aura, or Equipment), `:attached` (the
  enchanted or equipped object), `{:same_object, _}` (exact object identity),
  any proper conjunction `{:and, preds}` containing one (such as
  `{:and, [:permanent, {:type, :creature}, :attached]}` for "enchanted
  creature"), and a singleton disjunction `{:or, [single]}`. Every category or
  filter predicate — including `:permanent`, `:other`, `:card`, `{:type, _}`,
  `{:not, _}`, `{:attached_to_slot, _}`, `{:source_matches, _}`, and
  multi-branch `{:or, [_, _]}` — returns `false`, because those choose from a
  candidate pool and keep their action-specific prompt key.

  Classification is strictly text-driven (based on predicate shape), never
  board-driven: having only one matching creature on the battlefield does not
  turn "sacrifice another creature" into a named single-object check.
  """
  @spec names_single_object?(term()) :: boolean()
  def names_single_object?(:self), do: true
  def names_single_object?(:attached), do: true
  def names_single_object?({:same_object, _}), do: true

  def names_single_object?({:and, preds}) when is_list(preds) do
    not List.improper?(preds) and Enum.any?(preds, &names_single_object?/1)
  end

  def names_single_object?({:or, [single]}), do: names_single_object?(single)
  def names_single_object?(_), do: false

  defp effective_copy_base_for_ctx(%GameObject{} = obj), do: GameObject.effective_copy_base(obj)
  defp effective_copy_base_for_ctx(%LKI{} = lki), do: LKI.effective_copy_base(lki)
  defp effective_copy_base_for_ctx(obj) when is_map(obj), do: Map.get(obj, :base)

  @doc """
  Evaluates whether an object with effective characteristics `chars` matches
  `pred` under `ctx` (with observer/source controller in `ctx.controller_id`).
  """
  @spec matches_object?(map(), term(), context()) :: boolean()
  defdelegate matches_object?(chars, pred, ctx), to: Match

  @doc """
  Evaluates whether player `pid` matches `pred` under `ctx`.
  """
  @spec matches_player?(Player.id(), term(), context()) :: boolean()
  defdelegate matches_player?(pid, pred, ctx), to: Match

  @doc """
  Returns `true` if `pred` can match an object on `:stack`.

  Used during CR 603.3d trigger pre-filtering to decide whether a waiting
  trigger's targetability might depend on objects currently on the stack before
  prompting `:order_triggers`.
  """
  @spec can_match_stack?(term()) :: boolean()
  defdelegate can_match_stack?(pred), to: Match
end
