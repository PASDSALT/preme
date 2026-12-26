defmodule Preme.Predicate.Facts do
  @moduledoc """
  Single owner for supplying observation-time and observer/source facts to
  `Preme.Predicate.Match` and to `Preme.IR.Eval` when evaluating filters and
  quantities over matching objects.

  `Preme.Predicate.Match` stays pure and owns predicate meaning;
  `Preme.IR.Eval` stays the owner of subject, value, and condition evaluation.
  This module owns *who supplies the facts*, *which snapshot and observation
  mode* they come from, and *which facts are explicitly unavailable*:

    * `:live` (`live/2`, `from_eval_ctx/3`) — current game state with a single
      reused `chars_map` snapshot (`Preme.Characteristics.all/1` when not
      already supplied).
    * `:partial_layer` (`partial_layer/3`) — inside `Preme.Layers` against the
      in-progress `working` map; never calls `Preme.Characteristics` (preventing
      layer re-entry) and marks Layer-7-dependent `:source_power` and `:x_value`
      explicitly `:unavailable`.
    * `:last_known` (`last_known/2`) — strictly reads `%Preme.LKI{}` departure
      records and never consults live `state.objects` or live `state.combat` for
      the subject or source (raises `ArgumentError` if handed a live
      `%Preme.GameObject{}`).
    * `:stack_preview` (`stack_preview/2`) — evaluates a card outside `:stack`
      as a hypothetical stack spell (`zone: :stack`, `kind: :card` by default,
      combat flags explicitly `false`), never reading battlefield combat state.
    * `payment/2` — live payment-candidate selection where `:x_value`,
      `:choices`, `:source_power`, and target slots are explicitly `:unavailable`.

  Unavailable facts are stored as `:unavailable` and omitted from the prepared
  `Preme.Predicate.context()` map so `Preme.Predicate.Match`'s strict `fact!/2`
  raises `KeyError` on both positive and negated predicates rather than silently
  coercing absent facts to `false` or `0`. In particular, explicit `x_value: 0`
  becomes `{:ok, 0}` whereas `x_value: nil` or omitted becomes `:unavailable`.
  """

  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.LKI
  alias Preme.ObjectInfo
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Predicate.Match
  alias Preme.TermIdentity
  alias Preme.TurnHistory
  alias Preme.Zones

  @type observation :: :live | :partial_layer | :last_known | :stack_preview
  @type optional_fact(v) :: {:ok, v} | :unavailable

  @type t :: %__MODULE__{
          state: GameState.t(),
          observation: observation(),
          chars_map: map() | nil,
          controller_id: Player.id() | nil,
          source_object_id: GameObject.object_id() | nil,
          source_entity_id: non_neg_integer() | nil,
          source_host_id: GameObject.object_id() | nil,
          source_power: optional_fact(integer() | nil),
          x_value: optional_fact(non_neg_integer()),
          choices: optional_fact(map()),
          triggering_player_id: Player.id() | nil,
          chosen_targets: optional_fact(map()),
          valid_targets: optional_fact(map()),
          targets: optional_fact(map()),
          resolved_objects: map(),
          zone_override: atom() | tuple() | nil,
          kind_override: atom() | nil
        }

  @enforce_keys [:state, :observation]
  defstruct [
    :state,
    :observation,
    chars_map: nil,
    controller_id: nil,
    source_object_id: nil,
    source_entity_id: nil,
    source_host_id: nil,
    source_power: :unavailable,
    x_value: :unavailable,
    choices: :unavailable,
    triggering_player_id: nil,
    chosen_targets: :unavailable,
    valid_targets: :unavailable,
    targets: :unavailable,
    resolved_objects: %{},
    zone_override: nil,
    kind_override: nil
  ]

  # --- Constructors ---

  @doc """
  Builds a live-state fact supplier, reusing `opts[:chars_map]` when provided
  or computing `Preme.Characteristics.all/1` once (pass `chars_map: :none` when
  a single-object caller already holds characteristics and does not need a
  board-wide snapshot).

  Source entity ID, host ID, source power (live normalized per CR 208.3 / 107.2,
  departed via LKI per CR 608.2h, missing/phased-out as `nil`), and source
  choices are resolved once for the observer unless explicitly marked
  `:unavailable`.
  """
  @spec live(GameState.t() | map(), keyword()) :: t()
  def live(state, opts \\ []) when is_map(state) do
    chars_map =
      case Keyword.fetch(opts, :chars_map) do
        {:ok, cm} when is_map(cm) -> cm
        {:ok, :none} -> nil
        _ -> Characteristics.all(state)
      end

    src_oid = Keyword.get(opts, :source_object_id)

    %__MODULE__{
      state: state,
      observation: :live,
      chars_map: chars_map,
      controller_id: Keyword.get(opts, :controller_id),
      source_object_id: src_oid,
      source_entity_id:
        resolve_source_entity_id(state, src_oid, Keyword.get(opts, :source_entity_id), :live),
      source_host_id: resolve_source_host_id(state, src_oid, :live),
      source_power: resolve_opt_source_power(state, src_oid, chars_map, :live, opts),
      x_value: normalize_x_value(Keyword.get(opts, :x_value, :unavailable)),
      choices: resolve_opt_choices(state, src_oid, :live, opts),
      triggering_player_id: Keyword.get(opts, :triggering_player_id),
      chosen_targets: optional_map_fact(opts, :chosen_targets),
      valid_targets: optional_map_fact(opts, :valid_targets),
      targets: optional_map_fact(opts, :targets),
      resolved_objects: Keyword.get(opts, :resolved_objects, %{})
    }
  end

  @doc """
  Builds a fact supplier for partially evaluated layer contexts inside
  `Preme.Layers`.

  Reads characteristics strictly from `working` (falling back to
  `ObjectInfo.characteristics/3` -> `Layers.fast_characteristics/1` for objects
  not in `working`) and never calls `Preme.Characteristics.all/1` or
  `Preme.Characteristics.get/2`. Marks `:source_power` and `:x_value`
  `:unavailable` by default so pre-Layer-7 filters cannot read unfinished P/T or
  absent X.
  """
  @spec partial_layer(GameState.t() | map(), map(), keyword()) :: t()
  def partial_layer(state, working, opts \\ []) when is_map(state) and is_map(working) do
    src_oid = Keyword.get(opts, :source_object_id)

    %__MODULE__{
      state: state,
      observation: :partial_layer,
      chars_map: working,
      controller_id: Keyword.get(opts, :controller_id),
      source_object_id: src_oid,
      source_entity_id:
        resolve_source_entity_id(
          state,
          src_oid,
          Keyword.get(opts, :source_entity_id),
          :partial_layer
        ),
      source_host_id: resolve_source_host_id(state, src_oid, :partial_layer),
      source_power:
        case Keyword.fetch(opts, :source_power) do
          {:ok, :unavailable} -> :unavailable
          {:ok, val} -> {:ok, val}
          :error -> :unavailable
        end,
      x_value: normalize_x_value(Keyword.get(opts, :x_value, :unavailable)),
      choices: resolve_opt_choices(state, src_oid, :partial_layer, opts),
      triggering_player_id: Keyword.get(opts, :triggering_player_id),
      chosen_targets: optional_map_fact(opts, :chosen_targets),
      valid_targets: optional_map_fact(opts, :valid_targets),
      targets: optional_map_fact(opts, :targets),
      resolved_objects: Keyword.get(opts, :resolved_objects, %{})
    }
  end

  @doc """
  Builds a last-known-information fact supplier (`:last_known` observation mode).

  Reads strictly from `%Preme.LKI{}` departure records and never consults live
  `state.objects` or live `state.combat` for either subject or source facts.
  Passing a live `%Preme.GameObject{}` to `object_context/3` under `:last_known`
  raises `ArgumentError`.
  """
  @spec last_known(GameState.t() | map(), keyword()) :: t()
  def last_known(state, opts \\ []) when is_map(state) do
    src_oid = Keyword.get(opts, :source_object_id)

    %__MODULE__{
      state: state,
      observation: :last_known,
      chars_map: nil,
      controller_id: Keyword.get(opts, :controller_id),
      source_object_id: src_oid,
      source_entity_id:
        resolve_source_entity_id(
          state,
          src_oid,
          Keyword.get(opts, :source_entity_id),
          :last_known
        ),
      source_host_id: resolve_source_host_id(state, src_oid, :last_known),
      source_power: resolve_opt_source_power(state, src_oid, nil, :last_known, opts),
      x_value: normalize_x_value(Keyword.get(opts, :x_value, :unavailable)),
      choices: resolve_opt_choices(state, src_oid, :last_known, opts),
      triggering_player_id: Keyword.get(opts, :triggering_player_id),
      chosen_targets: optional_map_fact(opts, :chosen_targets),
      valid_targets: optional_map_fact(opts, :valid_targets),
      targets: optional_map_fact(opts, :targets),
      resolved_objects: Keyword.get(opts, :resolved_objects, %{})
    }
  end

  @doc """
  Builds a stack-preview fact supplier for evaluating an off-stack card as if
  it were a spell on `:stack` (for example in cost modifiers, conditional flash,
  mana-of-any-type permissions, and next-spell continuous effects).

  Explicitly sets `zone: :stack` (overridable via `:zone`), `kind` override
  (defaulting to the candidate's own kind or `:card`), and forces combat flags
  to `false` so battlefield combat state is never read for a stack preview.
  """
  @spec stack_preview(GameState.t() | map(), keyword()) :: t()
  def stack_preview(state, opts \\ []) when is_map(state) do
    src_oid = Keyword.get(opts, :source_object_id)
    chars_map = Keyword.get(opts, :chars_map)

    %__MODULE__{
      state: state,
      observation: :stack_preview,
      chars_map: if(is_map(chars_map), do: chars_map, else: nil),
      controller_id: Keyword.get(opts, :controller_id),
      source_object_id: src_oid,
      source_entity_id:
        resolve_source_entity_id(
          state,
          src_oid,
          Keyword.get(opts, :source_entity_id),
          :stack_preview
        ),
      source_host_id: resolve_source_host_id(state, src_oid, :stack_preview),
      source_power:
        case Keyword.fetch(opts, :source_power) do
          {:ok, :unavailable} -> :unavailable
          {:ok, val} -> {:ok, val}
          :error -> :unavailable
        end,
      x_value: normalize_x_value(Keyword.get(opts, :x_value, :unavailable)),
      choices: resolve_opt_choices(state, src_oid, :stack_preview, opts),
      triggering_player_id: Keyword.get(opts, :triggering_player_id),
      chosen_targets: optional_map_fact(opts, :chosen_targets),
      valid_targets: optional_map_fact(opts, :valid_targets),
      targets: optional_map_fact(opts, :targets),
      resolved_objects: Keyword.get(opts, :resolved_objects, %{}),
      zone_override: Keyword.get(opts, :zone, :stack),
      kind_override: Keyword.get(opts, :kind)
    }
  end

  @doc """
  Builds a live payment-candidate fact supplier where `:x_value`, `:choices`,
  `:source_power`, and target-slot maps are explicitly `:unavailable`.
  """
  @spec payment(GameState.t() | map(), keyword()) :: t()
  def payment(state, opts \\ []) when is_map(state) do
    opts =
      opts
      |> Keyword.put_new(:x_value, :unavailable)
      |> Keyword.put_new(:choices, :unavailable)
      |> Keyword.put_new(:source_power, :unavailable)
      |> Keyword.put_new(:chosen_targets, :unavailable)
      |> Keyword.put_new(:valid_targets, :unavailable)
      |> Keyword.put_new(:targets, :unavailable)

    live(state, opts)
  end

  @doc """
  Builds or reuses a `%Preme.Predicate.Facts{}` from an evaluation/effect `ctx`
  map (`Preme.IR.Eval`, `Preme.Effects.*`).

  Centralizes snapshot and observation reuse:

    * Honors the effective observation (`:partial_layer` when `ctx[:layer_working?]`
      is `true` with a `working` map; `:live` otherwise), never promoting a
      cached `:partial_layer` observation or working map to `:live` and never
      letting a cached `:live` observation override `:partial_layer` or a new
      working map.
    * Always honors the effective `controller_id`, `source_object_id`,
      `source_entity_id`, `choices`, `targets`, `chosen_targets`, `valid_targets`,
      `triggering_player_id`, `resolved_objects`, and `x_value` (preserving the
      distinction between explicit `0` and absent/`:unavailable`).
    * Reuses an unchanged `:live` characteristics snapshot from `ctx[:facts]`
      only when `state` matches and no explicit `chars_map` supersedes it,
      discarding stale snapshots whenever `state` changes.
  """
  @spec from_eval_ctx(GameState.t() | map(), map(), keyword()) :: t()
  def from_eval_ctx(state, ctx, opts \\ []) when is_map(state) and is_map(ctx) do
    existing = cached_facts(ctx)
    same_state? = match?(%__MODULE__{}, existing) and same_state?(existing.state, state)
    base_opts = eval_base_opts(ctx, opts)

    case desired_eval_observation(ctx) do
      :partial_layer ->
        partial_layer(state, Map.fetch!(ctx, :chars_map), base_opts)

      :live ->
        live_opts =
          case resolve_live_chars_opt(ctx, opts, existing, same_state?) do
            :compute -> base_opts
            chars_opt -> Keyword.put(base_opts, :chars_map, chars_opt)
          end

        live(state, live_opts)
    end
  end

  @doc """
  Returns the effective characteristics map for `(state, ctx)` when one is
  already available and valid for `state` and the requested observation, or
  `nil` if the caller should evaluate fresh characteristics.

  Uses the same centralized reuse policy as `from_eval_ctx/3`: never promotes
  a `:partial_layer` snapshot to `:live` and never returns a stale snapshot
  belonging to a different `state`.
  """
  @spec chars_map_for_state(GameState.t() | map(), map()) :: map() | nil
  def chars_map_for_state(state, ctx) when is_map(state) and is_map(ctx) do
    existing = cached_facts(ctx)
    same_state? = match?(%__MODULE__{}, existing) and same_state?(existing.state, state)

    case desired_eval_observation(ctx) do
      :partial_layer ->
        Map.fetch!(ctx, :chars_map)

      :live ->
        case resolve_live_chars_opt(ctx, [], existing, same_state?) do
          cm when is_map(cm) -> cm
          _ -> nil
        end
    end
  end

  defp cached_facts(ctx) do
    case Map.get(ctx, :facts) do
      %__MODULE__{} = facts -> facts
      _ -> nil
    end
  end

  defp same_state?(a, b), do: TermIdentity.same?(a, b) or a == b

  defp desired_eval_observation(ctx) do
    if Map.get(ctx, :layer_working?, false) == true and is_map(Map.get(ctx, :chars_map)) do
      :partial_layer
    else
      :live
    end
  end

  defp resolve_live_chars_opt(ctx, opts, existing, same_state?) do
    cond do
      is_map(Keyword.get(opts, :chars_map)) ->
        opts[:chars_map]

      Keyword.get(opts, :chars_map) == :none ->
        :none

      is_map(Map.get(ctx, :chars_map)) ->
        resolve_ctx_live_chars(ctx.chars_map, existing, same_state?)

      same_state? and
          match?(%__MODULE__{observation: :live, chars_map: cm} when is_map(cm), existing) ->
        existing.chars_map

      true ->
        :compute
    end
  end

  defp resolve_ctx_live_chars(ctx_cm, existing, same_state?) do
    cond do
      # Never promote a cached :partial_layer working map to :live.
      match?(%__MODULE__{observation: :partial_layer, chars_map: cm} when is_map(cm), existing) and
          TermIdentity.same?(ctx_cm, existing.chars_map) ->
        :compute

      # Discard an attached chars_map that belonged to a different game state.
      match?(%__MODULE__{chars_map: cm} when is_map(cm), existing) and not same_state? and
          TermIdentity.same?(ctx_cm, existing.chars_map) ->
        :compute

      true ->
        ctx_cm
    end
  end

  defp eval_base_opts(ctx, opts) do
    base_opts = [
      controller_id: Keyword.get(opts, :controller_id, Map.get(ctx, :controller_id)),
      source_object_id: Keyword.get(opts, :source_object_id, Map.get(ctx, :source_object_id)),
      source_entity_id: Keyword.get(opts, :source_entity_id, Map.get(ctx, :source_entity_id)),
      x_value: Keyword.get(opts, :x_value, Map.get(ctx, :x_value, :unavailable)),
      choices: Keyword.get(opts, :choices, Map.get(ctx, :choices)),
      triggering_player_id:
        Keyword.get(opts, :triggering_player_id, Map.get(ctx, :triggering_player_id)),
      targets: Keyword.get(opts, :targets, Map.get(ctx, :targets, %{})),
      chosen_targets:
        Keyword.get(opts, :chosen_targets, Map.get(ctx, :chosen_targets, :unavailable)),
      valid_targets:
        Keyword.get(opts, :valid_targets, Map.get(ctx, :valid_targets, :unavailable)),
      resolved_objects: Keyword.get(opts, :resolved_objects, %{})
    ]

    case Keyword.fetch(opts, :source_power) do
      {:ok, sp} -> Keyword.put(base_opts, :source_power, sp)
      :error -> base_opts
    end
  end

  @doc """
  Attaches `facts` onto an evaluation `ctx` map so nested `Preme.IR.Eval` calls
  can reuse its snapshot through `from_eval_ctx/3` and `chars_map_for_state/2`
  without introducing a new `ctx[:chars_map]`.

  When installing `:live` facts onto a non-working `ctx` that carried an invalid
  or superseded `ctx[:chars_map]` (such as a rejected `:partial_layer` working
  map after leaving a layer, or a stale snapshot from an earlier game state),
  clears that carried `:chars_map` so nested reads cannot resurrect it as an
  explicit override. Legitimate `:partial_layer` working maps and matching
  explicit `:live` overrides are preserved.
  """
  @spec attach_to_eval_ctx(map(), t()) :: map()
  def attach_to_eval_ctx(ctx, %__MODULE__{} = facts) when is_map(ctx) do
    ctx =
      if invalid_carried_chars_map?(ctx, facts) do
        Map.delete(ctx, :chars_map)
      else
        ctx
      end

    Map.put(ctx, :facts, facts)
  end

  defp invalid_carried_chars_map?(ctx, %__MODULE__{observation: :live} = facts) do
    case Map.get(ctx, :chars_map) do
      ctx_cm when is_map(ctx_cm) ->
        if desired_eval_observation(ctx) == :partial_layer do
          false
        else
          existing = cached_facts(ctx)

          same_state? =
            match?(%__MODULE__{}, existing) and same_state?(existing.state, facts.state)

          resolve_ctx_live_chars(ctx_cm, existing, same_state?) == :compute or
            (is_map(facts.chars_map) and not TermIdentity.same?(ctx_cm, facts.chars_map))
        end

      _ ->
        false
    end
  end

  defp invalid_carried_chars_map?(_ctx, _facts), do: false

  @doc """
  Returns a copy of `facts` with `controller_id` replaced while reusing the
  existing `chars_map` and source facts.
  """
  @spec with_controller(t(), Player.id() | nil) :: t()
  def with_controller(%__MODULE__{} = facts, pid), do: %{facts | controller_id: pid}

  @doc """
  Returns a copy of `facts` with `resolved_objects` replaced while reusing the
  existing `chars_map` and source facts.
  """
  @spec with_resolved_objects(t(), map()) :: t()
  def with_resolved_objects(%__MODULE__{} = facts, resolved) when is_map(resolved),
    do: %{facts | resolved_objects: resolved}

  @doc "Returns `{:ok, x}` when an integer X was supplied, or `:unavailable`."
  @spec x_value(t()) :: optional_fact(non_neg_integer())
  def x_value(%__MODULE__{x_value: x}), do: x

  @doc "Returns `{:ok, power_or_nil}` when source power was resolved, or `:unavailable`."
  @spec source_power(t()) :: optional_fact(integer() | nil)
  def source_power(%__MODULE__{source_power: sp}), do: sp

  @doc """
  Looks up characteristics for `oid` respecting `facts.observation` without
  accidentally re-entering `Preme.Layers` or reading live objects in
  `:last_known` mode.
  """
  @spec object_chars(t(), GameObject.object_id()) :: map() | nil
  def object_chars(
        %__MODULE__{observation: :partial_layer, state: state, chars_map: working},
        oid
      ) do
    Map.get(working, oid) || ObjectInfo.characteristics(state, oid, working)
  end

  def object_chars(%__MODULE__{observation: :last_known, state: state}, oid) do
    case ObjectInfo.record(state, oid) do
      %LKI{characteristics: chars} -> chars
      _ -> nil
    end
  end

  def object_chars(%__MODULE__{state: state, chars_map: cm}, oid) when is_map(cm) do
    Map.get(cm, oid) || ObjectInfo.characteristics(state, oid, cm)
  end

  def object_chars(%__MODULE__{state: state, chars_map: nil}, oid) do
    ObjectInfo.characteristics(state, oid)
  end

  # --- Predicate Context Construction ---

  @doc """
  Builds the `t:Preme.Predicate.context/0` map for `obj` under `facts`, merging
  optional context-specific `extra` facts (such as `:ability_source_chars` /
  `:ability_source_ctx` for stack abilities).

  Raises `ArgumentError` if `facts.observation == :last_known` and `obj` is a live
  `%Preme.GameObject{}` so last-known contexts cannot accidentally read live
  objects.
  """
  @spec object_context(t(), GameObject.t() | LKI.t() | map() | nil, map()) :: Predicate.context()
  def object_context(facts, obj, extra \\ %{})

  def object_context(%__MODULE__{observation: :last_known}, %GameObject{} = obj, _extra) do
    raise ArgumentError,
          "cannot read live GameObject #{inspect(obj.object_id)} in :last_known observation context"
  end

  def object_context(%__MODULE__{} = facts, obj, extra) when is_map(extra) do
    obj_map = obj || %{}
    oid = Map.get(obj_map, :object_id, Map.get(extra, :object_id))
    {attacking, blocking} = combat_flags(facts, obj, oid)
    zone = facts.zone_override || Map.get(extra, :zone, Map.get(obj_map, :zone))

    kind =
      facts.kind_override ||
        Map.get(extra, :kind, Map.get(obj_map, :kind)) ||
        if(facts.observation == :stack_preview, do: :card, else: nil)

    base =
      facts.state
      |> build_object_facts(
        obj,
        oid,
        facts.source_object_id,
        facts.source_host_id,
        attacking,
        blocking,
        zone,
        kind
      )
      |> maybe_put_present(:controller_id, facts.controller_id)
      |> maybe_put_present(:source_object_id, facts.source_object_id)
      |> maybe_put_present(:source_entity_id, facts.source_entity_id)
      |> maybe_put_present(:triggering_player_id, facts.triggering_player_id)
      |> maybe_put_non_empty(:resolved_objects, facts.resolved_objects)

    base
    |> put_optional_fact(:source_power, facts.source_power)
    |> put_optional_fact(:x_value, facts.x_value)
    |> put_optional_fact(:choices, facts.choices)
    |> put_optional_fact(:chosen_targets, facts.chosen_targets)
    |> put_optional_fact(:valid_targets, facts.valid_targets)
    |> put_optional_fact(:targets, facts.targets)
    |> merge_extra(extra)
  end

  @doc """
  Builds the `t:Preme.Predicate.context/0` map for player predicates under `facts`.
  """
  @spec player_context(t(), map()) :: Predicate.context()
  def player_context(%__MODULE__{} = facts, extra \\ %{}) when is_map(extra) do
    %{
      controller_id: facts.controller_id,
      triggering_player_id: facts.triggering_player_id
    }
    |> put_optional_fact(:chosen_targets, facts.chosen_targets)
    |> merge_extra(extra)
  end

  @doc """
  Legacy low-level entry point backing `Preme.Predicate.context_for_object/3`.

  Populates the shared object, combat, attachment, and turn-history facts on top
  of a caller-provided map without triggering layer evaluation.
  """
  @spec context_for_object(GameState.t(), GameObject.t() | LKI.t() | map(), map()) ::
          Predicate.context()
  def context_for_object(state, obj, caller) do
    oid = Map.get(obj, :object_id)
    src = Map.get(caller, :source_object_id)

    {attacking, blocking} =
      case obj do
        %LKI{} ->
          {obj.attacking?, obj.blocking?}

        _ ->
          {CombatState.attacking?(state.combat, oid), CombatState.blocking?(state.combat, oid)}
      end

    zone = Map.get(caller, :zone, Map.get(obj, :zone))
    kind = Map.get(caller, :kind, Map.get(obj, :kind))
    host = if src, do: ObjectInfo.host_id(state, src)

    Map.merge(
      caller,
      build_object_facts(state, obj, oid, src, host, attacking, blocking, zone, kind)
    )
  end

  # Single source of truth for per-object facts supplied to Predicate.Match.
  defp build_object_facts(state, obj, oid, src, host, attacking, blocking, zone, kind) do
    obj_map = obj || %{}
    history = state.turn_history
    stack = Map.get(obj_map, :stack_data)

    %{
      object_id: oid,
      entity_id: Map.get(obj_map, :entity_id),
      owner_id: Map.get(obj_map, :owner_id),
      zone: zone,
      kind: kind,
      token?: kind == :token,
      tapped?: Map.get(obj_map, :tapped?, false),
      face_down?: Map.get(obj_map, :face_down?, false),
      base: effective_copy_base_for_ctx(obj),
      stack_data: stack,
      attached_to: Map.get(obj_map, :attached_to),
      counters: Map.get(obj_map, :counters, %{}),
      attacking?: attacking,
      blocking?: blocking,
      in_combat?: attacking or blocking,
      attached_to_source?: host != nil and host == oid,
      turn_number: state.turn_number,
      entered_turn: Map.get(obj_map, :entered_turn),
      damage_pairs: history.damage_dealt_this_turn,
      combat_damage_to_players: history.combat_damage_to_players,
      dealt_damage_by_self_this_turn?: TurnHistory.dealt_damage_this_turn?(history, src, oid),
      put_in_graveyard_this_turn?: TurnHistory.put_in_graveyard_this_turn?(history, oid),
      spells_cast: history.spells_cast,
      cast_from_own_hand?: Map.get(stack || %{}, :cast_from_own_hand?, false),
      origin_zone: Map.get(stack || %{}, :origin_zone),
      single_target?: single_target?(stack)
    }
  end

  # --- Matching and Live-Zone Query Helpers ---

  @doc """
  Evaluates normalized predicate `pred` against `obj` (with `chars`) using `facts`.
  """
  @spec matches_object?(t(), GameObject.t() | LKI.t() | map() | nil, map(), term(), map()) ::
          boolean()
  def matches_object?(%__MODULE__{} = facts, obj, chars, pred, extra \\ %{}) do
    Match.matches_object?(chars, Match.normalize(pred), object_context(facts, obj, extra))
  end

  @doc """
  Evaluates normalized predicate `pred` against player `pid` using `facts`.
  """
  @spec matches_player?(t(), Player.id(), term(), map()) :: boolean()
  def matches_player?(%__MODULE__{} = facts, pid, pred, extra \\ %{}) do
    Match.matches_player?(pid, Match.normalize(pred), player_context(facts, extra))
  end

  @doc """
  Returns object IDs in `zone` (in zone order) matching `pred` under `facts`,
  reusing `facts.chars_map` without rebuilding snapshots.

  ## Options

    * `:controlled_by` — require `chars.controller_id === pid`.
    * `:excluded_oids` — `MapSet` of object IDs to skip.
    * `:excluded_entity_ids` — `MapSet` of entity IDs to skip.
    * `:untapped_only?` — when `true`, require `obj.tapped? === false`.
    * `:extra_filter` — optional `fn obj, chars -> boolean() end` checked before
      predicate matching.
  """
  @spec matching_zone_ids(t(), atom() | tuple(), term(), keyword()) :: [GameObject.object_id()]
  def matching_zone_ids(%__MODULE__{state: state} = facts, zone, pred, opts \\ []) do
    norm_pred = Match.normalize(pred)
    filter_opts = parse_zone_filter_opts(opts)

    state
    |> Zones.ids(zone)
    |> Enum.filter(&zone_oid_matches?(facts, &1, norm_pred, filter_opts))
  end

  @doc """
  Counts objects in `zone` matching `pred` under `facts`, reusing
  `facts.chars_map` without allocating intermediate match lists or rebuilding
  snapshots. Accepts the same options as `matching_zone_ids/4`.
  """
  @spec count_zone_objects(t(), atom() | tuple(), term(), keyword()) :: non_neg_integer()
  def count_zone_objects(%__MODULE__{state: state} = facts, zone, pred, opts \\ []) do
    norm_pred = Match.normalize(pred)
    filter_opts = parse_zone_filter_opts(opts)

    state
    |> Zones.ids(zone)
    |> Enum.count(&zone_oid_matches?(facts, &1, norm_pred, filter_opts))
  end

  @doc """
  Resolves canonical source power for `src_oid` under `observation` (CR 208.3 /
  CR 107.2 / CR 608.2h):

    * Live object in `state.objects` (in `:live` / `:partial_layer` / `:stack_preview`):
      effective integer power, or `0` when `power` is `nil` (noncreature).
    * Departed object with an `%LKI{}` record: recorded integer power, or `0`
      when recorded `power` is `nil`.
    * Unknown, phased-out, or `nil` source: `nil` (so even mana value `0` fails
      `{:source_stat, :power}` comparisons).
    * Under `:last_known` observation: reads strictly from `%LKI{}` records and
      never consults live `state.objects`.
  """
  @spec resolve_source_power(
          GameState.t(),
          GameObject.object_id() | nil,
          map() | nil,
          observation()
        ) :: integer() | nil
  def resolve_source_power(_state, nil, _chars_map, _observation), do: nil

  def resolve_source_power(state, src_oid, _chars_map, :last_known) when is_integer(src_oid) do
    resolve_lki_source_power(state, src_oid)
  end

  def resolve_source_power(state, src_oid, chars_map, :partial_layer) when is_integer(src_oid) do
    if Map.has_key?(state.objects, src_oid) do
      case Map.get(chars_map || %{}, src_oid) ||
             ObjectInfo.characteristics(state, src_oid, chars_map) do
        %{power: power} -> normalize_power(power)
        _ -> nil
      end
    else
      resolve_lki_source_power(state, src_oid)
    end
  end

  def resolve_source_power(state, src_oid, chars_map, _observation) when is_integer(src_oid) do
    if Map.has_key?(state.objects, src_oid) do
      chars =
        case chars_map do
          %{^src_oid => c} -> c
          cm when is_map(cm) -> ObjectInfo.characteristics(state, src_oid, cm)
          _ -> ObjectInfo.characteristics(state, src_oid)
        end

      case chars do
        %{power: power} -> normalize_power(power)
        _ -> nil
      end
    else
      resolve_lki_source_power(state, src_oid)
    end
  end

  def resolve_source_power(_state, _src_oid, _chars_map, _observation), do: nil

  # --- Internal helpers ---

  defp parse_zone_filter_opts(opts) do
    %{
      controlled_by: Keyword.get(opts, :controlled_by, :any),
      excluded_oids: Keyword.get(opts, :excluded_oids),
      excluded_entity_ids: Keyword.get(opts, :excluded_entity_ids),
      untapped_only?: Keyword.get(opts, :untapped_only?, false),
      extra_filter: Keyword.get(opts, :extra_filter)
    }
  end

  defp zone_oid_matches?(%__MODULE__{state: state} = facts, oid, norm_pred, fopts) do
    with false <- excluded_oid?(fopts.excluded_oids, oid),
         %GameObject{} = obj <- Map.get(state.objects, oid),
         false <- excluded_eid?(fopts.excluded_entity_ids, obj.entity_id),
         true <- not fopts.untapped_only? or obj.tapped? === false,
         %{} = chars <- zone_object_chars(facts, oid),
         true <- fopts.controlled_by == :any or chars.controller_id === fopts.controlled_by,
         true <- is_nil(fopts.extra_filter) or fopts.extra_filter.(obj, chars) do
      Match.matches_object?(chars, norm_pred, object_context(facts, obj))
    else
      _ -> false
    end
  end

  defp zone_object_chars(%__MODULE__{observation: :live, chars_map: cm}, oid) when is_map(cm) do
    Map.get(cm, oid)
  end

  defp zone_object_chars(facts, oid), do: object_chars(facts, oid)

  defp excluded_oid?(nil, _oid), do: false
  defp excluded_oid?(set, oid), do: MapSet.member?(set, oid)

  defp excluded_eid?(nil, _eid), do: false
  defp excluded_eid?(set, eid), do: MapSet.member?(set, eid)

  defp combat_flags(%__MODULE__{observation: :stack_preview}, _obj, _oid), do: {false, false}
  defp combat_flags(_facts, %LKI{attacking?: att, blocking?: blk}, _oid), do: {att, blk}

  defp combat_flags(%__MODULE__{state: state}, _obj, oid) do
    {CombatState.attacking?(state.combat, oid), CombatState.blocking?(state.combat, oid)}
  end

  defp resolve_source_entity_id(_state, _src_oid, :unavailable, _obs), do: nil

  defp resolve_source_entity_id(_state, _src_oid, explicit, _obs) when is_integer(explicit),
    do: explicit

  defp resolve_source_entity_id(_state, nil, _explicit, _obs), do: nil

  defp resolve_source_entity_id(state, src_oid, _explicit, :last_known)
       when is_integer(src_oid) do
    case ObjectInfo.record(state, src_oid) do
      %LKI{entity_id: eid} -> eid
      _ -> nil
    end
  end

  defp resolve_source_entity_id(state, src_oid, _explicit, _obs) when is_integer(src_oid) do
    ObjectInfo.entity_id(state, src_oid)
  end

  defp resolve_source_entity_id(_state, _src_oid, _explicit, _obs), do: nil

  defp resolve_source_host_id(_state, nil, _obs), do: nil

  defp resolve_source_host_id(state, src_oid, :last_known) when is_integer(src_oid) do
    case ObjectInfo.record(state, src_oid) do
      %LKI{zone: :battlefield, attached_to: host} when is_integer(host) -> host
      _ -> nil
    end
  end

  defp resolve_source_host_id(state, src_oid, _obs) when is_integer(src_oid) do
    ObjectInfo.host_id(state, src_oid)
  end

  defp resolve_source_host_id(_state, _src_oid, _obs), do: nil

  defp resolve_opt_source_power(state, src_oid, chars_map, obs, opts) do
    case Keyword.fetch(opts, :source_power) do
      {:ok, :unavailable} -> :unavailable
      {:ok, val} -> {:ok, val}
      :error -> {:ok, resolve_source_power(state, src_oid, chars_map, obs)}
    end
  end

  defp resolve_lki_source_power(state, id) do
    case ObjectInfo.record(state, id) do
      %LKI{characteristics: %{power: power}} -> normalize_power(power)
      _ -> nil
    end
  end

  defp normalize_power(power) when is_integer(power), do: power
  defp normalize_power(_), do: 0

  defp normalize_x_value(x) when is_integer(x) and x >= 0, do: {:ok, x}
  defp normalize_x_value(_), do: :unavailable

  defp resolve_opt_choices(state, src_oid, obs, opts) do
    case Keyword.fetch(opts, :choices) do
      {:ok, :unavailable} ->
        :unavailable

      {:ok, explicit} when is_map(explicit) ->
        {:ok, Map.merge(source_choices(state, src_oid, obs), explicit)}

      _ ->
        {:ok, source_choices(state, src_oid, obs)}
    end
  end

  defp source_choices(_state, nil, _obs), do: %{}

  defp source_choices(state, src_oid, :last_known) when is_integer(src_oid) do
    case ObjectInfo.record(state, src_oid) do
      %LKI{choices: choices} when is_map(choices) -> choices
      _ -> %{}
    end
  end

  defp source_choices(state, src_oid, _obs) when is_integer(src_oid) do
    ObjectInfo.choices(state, src_oid) || %{}
  end

  defp source_choices(_state, _src_oid, _obs), do: %{}

  defp optional_map_fact(opts, key) do
    case Keyword.get(opts, key, :unavailable) do
      val when is_map(val) -> {:ok, val}
      _ -> :unavailable
    end
  end

  defp put_optional_fact(map, _key, :unavailable), do: map
  defp put_optional_fact(map, key, {:ok, val}), do: Map.put(map, key, val)

  defp maybe_put_present(map, _key, nil), do: map
  defp maybe_put_present(map, key, val), do: Map.put(map, key, val)

  defp maybe_put_non_empty(map, _key, m) when is_map(m) and map_size(m) == 0, do: map
  defp maybe_put_non_empty(map, key, val), do: Map.put(map, key, val)

  defp merge_extra(map, extra) when map_size(extra) == 0, do: map
  defp merge_extra(map, extra), do: Map.merge(map, extra)

  defp single_target?(%{targets: targets}) when is_map(targets),
    do: Enum.reduce(targets, 0, fn {_, refs}, n -> n + length(refs) end) == 1

  defp single_target?(_), do: false

  defp effective_copy_base_for_ctx(%GameObject{} = obj), do: GameObject.effective_copy_base(obj)
  defp effective_copy_base_for_ctx(%LKI{} = lki), do: LKI.effective_copy_base(lki)
  defp effective_copy_base_for_ctx(obj) when is_map(obj), do: Map.get(obj, :base)
  defp effective_copy_base_for_ctx(_), do: nil
end
