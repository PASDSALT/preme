defmodule Preme.IR.Eval do
  @moduledoc """
  Pure, read-only expression evaluator for `Preme.IR.Op` subject, numeric
  value, and boolean condition ASTs.

  Called throughout the rules engine—by `Preme.Effects.VM` and its effect
  helpers during resolution, `Preme.Layers` and `Preme.Characteristics` for
  static/layer conditions and characteristic-defining values,
  `Preme.CostModifiers`, `Preme.Replacements`, `Preme.Stack`,
  `Preme.Triggers.Queue`, and `Preme.PaymentPlanner.Capacity`.

  ## Evaluation Semantics

    * **Subject resolution (`resolve_refs/4` and wrappers):** Resolves
      `t:Preme.IR.Op.subject_expr/0` into deduplicated object and/or player
      references. Raw `resolve_refs/4` preserves departed object IDs and
      non-live players for last-known information (LKI) reads and divided-effect
      maps; `resolve_live_refs/4` filters to live objects and players;
      `resolve_objects/4` and `resolve_recipients/4` additionally follow
      same-effect public-zone moves (`env[:"$moved_objects"]`, CR 400.7j) and
      madness graveyard links (CR 400.7k / CR 702.35c);
      `resolve_objects_tracking_zone_change/4` also follows public-zone
      destinations of a triggering `MoveZone` event (CR 400.7e–f, CR 603.6c).
    * **Checked numeric & boolean evaluation (`eval_int_checked/4`,
      `eval_bool_checked/4`):** Returns `{:ok, value}` or `:no_information`
      whenever evaluation requires information about an illegal target slot or
      an illegal bound variable (CR 608.2b), never silently coercing missing
      target information to `0` or `false`. Boolean `:and` / `:or` use
      three-valued short-circuiting (`false` short-circuits `:and`; `true`
      short-circuits `:or`). Unchecked wrappers `eval_int/4` and `eval_bool/4`
      default `:no_information` to `0` and `false` respectively.
    * **Layer-safe characteristic reads:** When callers supply a precomputed
      `ctx[:chars_map]` (such as the working layer snapshot inside
      `Preme.Layers`), characteristic and graveyard card-type lookups read from
      that map instead of re-entering `Preme.Characteristics.get/2`.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.CombatState
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Op
  alias Preme.IR.TriggerAmounts
  alias Preme.IR.Variables
  alias Preme.LKI
  alias Preme.Player
  alias Preme.Predicate
  alias Preme.Triggers.CounterBatch
  alias Preme.TurnHistory
  alias Preme.Zones

  use Preme.Templates.ClauseRecorder,
    functions: [:do_resolve_refs, :eval_int_checked, :eval_bool_checked]

  @typedoc "Resolved entity reference: either a game object ID or a player ID."
  @type ref :: {:object, GameObject.object_id()} | {:player, Player.id()}

  @doc """
  Resolves `expr` into a deduplicated list of `{:object, oid} | {:player, pid}`
  references in deterministic order.

  Preserves departed object IDs and players who may have left the game without
  following zone moves, so callers that read last-known information (CR 608.2h)
  or look up divided-effect distributions keyed by originally chosen targets
  retain the original references.
  """
  @spec resolve_refs(GameState.t(), Op.subject_expr() | nil, map(), map()) :: [ref()]
  def resolve_refs(%GameState{} = state, expr, ctx, env \\ %{}) do
    state
    |> do_resolve_refs(expr, ctx, env)
    |> Enum.uniq()
  end

  @doc """
  Resolves `expr` into currently live object and player references, filtering
  out objects absent from `state.objects` and players who have left the game.

  Does not follow zone-change links; use `resolve_recipients/4` or
  `resolve_objects/4` when same-effect public-zone moves (CR 400.7j) should be
  followed.
  """
  @spec resolve_live_refs(GameState.t(), Op.subject_expr() | nil, map(), map()) :: [ref()]
  def resolve_live_refs(%GameState{} = state, expr, ctx, env \\ %{}) do
    state
    |> resolve_refs(expr, ctx, env)
    |> Enum.filter(fn
      {:object, oid} -> Map.has_key?(state.objects, oid)
      {:player, pid} -> Player.live?(state.players, pid)
    end)
  end

  @doc """
  Resolves effect recipients for `expr`, retaining player references and
  following the same zone-move links as `resolve_objects/4` (CR 400.7j and
  CR 400.7k madness graveyard links) for object references.

  Use `resolve_refs/4` instead when raw, pre-move references are required for
  LKI lookups or target-division maps.
  """
  def resolve_recipients(state, expr, ctx, env) do
    state
    |> resolve_refs(expr, ctx, env)
    |> Enum.flat_map(fn
      {:player, _} = player -> [player]
      ref -> for oid <- resolve_live_or_moved_object(state, ref, env), do: {:object, oid}
    end)
    |> Enum.uniq()
  end

  @doc """
  Resolves `expr` into a deduplicated list of live object IDs (CR 400.7,
  CR 400.7j, CR 400.7k, CR 608.2h).

  For each object reference absent from `state.objects`, follows same-effect
  public-zone moves recorded in `env[:"$moved_objects"]` and madness graveyard
  links in `state.turn_history.madness_graveyard_links`, dropping objects that
  cannot be located. Player references are ignored.
  """
  @spec resolve_objects(GameState.t(), Op.subject_expr() | nil, map(), map()) ::
          [GameObject.object_id()]
  def resolve_objects(%GameState{} = state, expr, ctx, env \\ %{}) do
    state
    |> resolve_refs(expr, ctx, env)
    |> Enum.flat_map(&resolve_live_or_moved_object(state, &1, env))
    |> Enum.uniq()
  end

  defp resolve_live_or_moved_object(state, {:object, oid}, env) do
    if Map.has_key?(state.objects, oid) do
      [oid]
    else
      with :error <- follow_effect_zone_moves(state, oid, env),
           :error <- follow_madness_graveyard_link(state, oid) do
        []
      else
        {:ok, new_oid} -> [new_oid]
      end
    end
  end

  defp resolve_live_or_moved_object(_state, _ref, _env), do: []

  @doc """
  Resolves `expr` into live object IDs with full zone-change tracking:

    * Same-effect public-zone moves via `env[:"$moved_objects"]` (CR 400.7j).
    * Public-zone destination tracking when the triggering `MoveZone` event
      moved the referenced object (CR 400.7e, CR 400.7f, CR 603.6c).
    * Madness exile-to-graveyard links (CR 400.7k, CR 702.35c).
    * Source aura graveyard tracking when an enchanted permanent leaves the
      battlefield and the aura moves to its owner's graveyard simultaneously or
      via the CR 704.5m state-based action (CR 400.7f).
  """
  @spec resolve_objects_tracking_zone_change(
          GameState.t(),
          Op.subject_expr() | nil,
          map(),
          map()
        ) :: [GameObject.object_id()]
  def resolve_objects_tracking_zone_change(%GameState{} = state, expr, ctx, env \\ %{}) do
    trigger_ev = Map.get(ctx, :triggering_event)

    state
    |> resolve_refs(expr, ctx, env)
    |> Enum.flat_map(&resolve_tracked_object(state, &1, ctx, env, trigger_ev))
    |> Enum.uniq()
  end

  defp resolve_tracked_object(state, {:object, oid}, ctx, env, trigger_ev) do
    if Map.has_key?(state.objects, oid) do
      [oid]
    else
      with :error <- follow_effect_zone_moves(state, oid, env),
           :error <- find_zone_change_destination_object(state, oid, trigger_ev),
           :error <- follow_madness_graveyard_link(state, oid),
           :error <- follow_aura_of_departed_permanent(state, oid, ctx) do
        []
      else
        {:ok, new_oid} -> [new_oid]
      end
    end
  end

  defp resolve_tracked_object(_state, _ref, _ctx, _env, _trigger_ev), do: []

  @doc """
  Resolves `expr` into a deduplicated list of player IDs, ignoring object
  references.

  Does not filter out players who have left the game; use
  `resolve_live_players_apnap/4` when iterating over active players in APNAP
  order.
  """
  @spec resolve_players(GameState.t(), Op.subject_expr() | nil, map(), map()) :: [Player.id()]
  def resolve_players(%GameState{} = state, expr, ctx, env \\ %{}) do
    state
    |> resolve_refs(expr, ctx, env)
    |> Enum.flat_map(fn
      {:player, pid} -> [pid]
      _ -> []
    end)
  end

  @doc """
  Resolves live players matching `subj` ordered in active-player,
  nonactive-player (APNAP) order (CR 101.4), excluding players who have left
  the game.
  """
  def resolve_live_players_apnap(state, subj, ctx, env) do
    resolved = MapSet.new(resolve_players(state, subj, ctx, env))

    state
    |> GameState.apnap_order(include_lost?: false)
    |> Enum.filter(fn pid ->
      MapSet.member?(resolved, pid) and Player.live?(state.players, pid)
    end)
  end

  # --- Numeric expression evaluation ---

  @doc """
  Evaluates numeric expression `expr` (`t:Preme.IR.Op.value_expr/0`), returning
  `{:ok, integer()}` or `:no_information` when evaluation depends on an illegal
  target slot or an illegal bound variable (CR 608.2b).

  Supports integer literals, `:x`, arithmetic and conditionals, object stats
  (with CR 608.2h LKI fallback for departed objects), player life totals,
  counts, turn/batch event aggregates, trigger amounts, and lexical integer
  variables (`{:var_int, key}`).

  Raises `ArgumentError` on unsupported expression shapes.
  """
  @spec eval_int_checked(GameState.t(), Op.value_expr(), map(), map()) ::
          {:ok, integer()} | :no_information
  def eval_int_checked(state, expr, ctx, env \\ %{})
  def eval_int_checked(_state, n, _ctx, _env) when is_integer(n), do: {:ok, n}
  def eval_int_checked(_state, :x, ctx, _env), do: {:ok, Map.get(ctx, :x_value) || 0}

  def eval_int_checked(_state, {:entry_copy_count, id}, ctx, _env) do
    event = CounterBatch.origin(ctx.triggering_event)
    {:ok, Map.get(Events.MoveZone.meta(event, :entry_copy_payments, %{}), id, 0)}
  end

  def eval_int_checked(state, {:neg, inner}, ctx, env) do
    with {:ok, v} <- eval_int_checked(state, inner, ctx, env), do: {:ok, -v}
  end

  def eval_int_checked(state, {op, a, b}, ctx, env)
      when op in [:add, :sub, :mul, :min, :max] do
    with {:ok, va} <- eval_int_checked(state, a, ctx, env),
         {:ok, vb} <- eval_int_checked(state, b, ctx, env) do
      {:ok, apply_int_op(op, va, vb)}
    end
  end

  def eval_int_checked(state, {:if, cond_expr, then_expr, else_expr}, ctx, env) do
    case eval_bool_checked(state, cond_expr, ctx, env) do
      {:ok, true} -> eval_int_checked(state, then_expr, ctx, env)
      {:ok, false} -> eval_int_checked(state, else_expr, ctx, env)
      :no_information -> :no_information
    end
  end

  # CR 608.2b / CR 608.2h: Illegal target slots yield :no_information (never 0);
  # non-target or legal-target objects resolve via resolve_refs/4 with LKI fallback.
  def eval_int_checked(state, {:object_stat, stat_key, obj_subj}, ctx, env) do
    if illegal_target_slot?(obj_subj, ctx, env) do
      :no_information
    else
      case resolve_objects_for_info(state, obj_subj, ctx, env) do
        [oid | _] -> {:ok, read_object_stat(state, oid, stat_key, ctx)}
        [] -> {:ok, 0}
      end
    end
  end

  def eval_int_checked(state, {:life_total, player_subj}, ctx, env) do
    eval_player_int_field(state, player_subj, :life, 0, ctx, env)
  end

  def eval_int_checked(state, {:starting_life, player_subj}, ctx, env) do
    eval_player_int_field(state, player_subj, :starting_life, 20, ctx, env)
  end

  def eval_int_checked(state, {:count, subj}, ctx, env) do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      refs =
        state
        |> resolve_refs(subj, ctx, env)
        |> Enum.filter(fn
          {:player, pid} -> Player.live?(state.players, pid)
          _ -> true
        end)

      {:ok, length(refs)}
    end
  end

  def eval_int_checked(state, {:sum_stat, stat, subj}, ctx, env)
      when stat in [:power, :toughness] do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      total =
        state
        |> resolve_objects_for_info(subj, ctx, env)
        |> Enum.reduce(0, fn oid, acc -> acc + read_object_stat(state, oid, stat, ctx) end)

      {:ok, total}
    end
  end

  # CR 107.1b / CR 614.12: Greatest power/toughness among resolved objects (signed for
  # non-empty sets; 0 when no matching objects exist). Callers like enters_with_counters
  # clamp <= 0 when creating counters (CR 107.1b).
  def eval_int_checked(state, {:max_stat, stat, subj}, ctx, env)
      when stat in [:power, :toughness] do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      case resolve_objects_for_info(state, subj, ctx, env) do
        [] ->
          {:ok, 0}

        oids ->
          best =
            oids
            |> Enum.map(&read_object_stat(state, &1, stat, ctx))
            |> Enum.max()

          {:ok, best}
      end
    end
  end

  # CR 119.3: Gross life gained this turn by the resolved player.
  def eval_int_checked(state, {:life_gained_this_turn, player_subj}, ctx, env) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      case resolve_players(state, player_subj, ctx, env) do
        [pid | _] -> {:ok, TurnHistory.life_gained(state.turn_history, pid)}
        _ -> {:ok, 0}
      end
    end
  end

  # CR 205.2a–b / CR 111.6 / CR 604.3: Count distinct card types among cards in the
  # specified graveyard zone(s). Restricts to `obj.kind == :card` (tokens aren't cards)
  # and avoids re-entering Layers when `ctx.chars_map` is already present.
  def eval_int_checked(state, {:count_card_types, scope}, ctx, _env)
      when scope in [:all_graveyards, :your_graveyard, :opponents_graveyards] do
    {:ok, graveyard_card_types_for_eval(state, scope, ctx)}
  end

  # CR 701.8a / CR 608.2h: Count objects actually destroyed in a bound batch whose
  # pre-destruction LKI matches `pred` (indestructible permanents emit no DestroyPermanent).
  def eval_int_checked(state, {:count_destroyed, {:var, key}, pred}, ctx, env)
      when is_atom(key) do
    evs = Variables.get(env, key, [])

    count =
      if is_list(evs) do
        base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)
        norm_pred = Predicate.normalize(pred)

        evs
        |> Enum.filter(&match?(%Events.DestroyPermanent{}, &1))
        |> Enum.uniq_by(& &1.object_id)
        |> Enum.count(&destroyed_event_matches?(state, &1, norm_pred, base_ctx))
      else
        0
      end

    {:ok, count}
  end

  def eval_int_checked(state, {:count_moved, {:var, key}, pred, dest}, ctx, env)
      when is_atom(key) do
    evs = Variables.get(env, key, [])

    count =
      if is_list(evs) do
        chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)
        base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)
        norm_pred = Predicate.normalize(pred)

        evs
        |> Enum.filter(fn
          %Events.MoveZone{to: to_zone} -> zone_matches_dest?(to_zone, dest)
          _ -> false
        end)
        |> Enum.uniq_by(& &1.object_id)
        |> Enum.count(fn %Events.MoveZone{object_id: oid, new_object_id: new_oid} ->
          moved_matches_predicate?(state, chars_map, oid, new_oid, norm_pred, base_ctx)
        end)
      else
        0
      end

    {:ok, count}
  end

  def eval_int_checked(_state, {:sum_life_lost, {:var, key}}, _ctx, env) when is_atom(key) do
    evs = Variables.get(env, key, [])

    total =
      if is_list(evs) do
        Enum.reduce(evs, 0, fn
          %Events.LifeChange{delta: delta}, acc when is_integer(delta) and delta < 0 ->
            acc + -delta

          _, acc ->
            acc
        end)
      else
        0
      end

    {:ok, total}
  end

  def eval_int_checked(_state, {:sum_excess_damage, {:var, key}}, _ctx, env) when is_atom(key) do
    evs = Variables.get(env, key, [])

    total =
      if is_list(evs) do
        Enum.reduce(evs, 0, fn
          %Events.DealDamage{excess: ex}, acc when is_integer(ex) and ex > 0 ->
            acc + ex

          _, acc ->
            acc
        end)
      else
        0
      end

    {:ok, total}
  end

  # CR 608.2h / CR 107.1b: Sum signed pre-departure stats across objects moved in a bound batch,
  # then clamp a negative final result to 0 per CR 107.1b.
  def eval_int_checked(state, {:sum_moved_stat, {:var, key}, stat}, _ctx, env)
      when is_atom(key) and stat in [:power, :toughness] do
    evs = Variables.get(env, key, [])

    total =
      if is_list(evs) do
        evs
        |> Enum.filter(&match?(%Events.MoveZone{}, &1))
        |> Enum.uniq_by(& &1.object_id)
        |> Enum.reduce(0, fn ev, acc -> acc + moved_lki_stat(state, ev, stat) end)
      else
        0
      end

    {:ok, max(total, 0)}
  end

  def eval_int_checked(state, {:count_distinct, key, subj}, ctx, env)
      when key in [:mana_value, :name] do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)

      count =
        state
        |> resolve_objects_for_info(subj, ctx, env)
        |> Enum.flat_map(&object_distinct_value(state, chars_map, &1, key, ctx))
        |> Enum.uniq()
        |> length()

      {:ok, count}
    end
  end

  def eval_int_checked(state, :ability_resolution_count_this_turn, ctx, _env) do
    src_oid = Map.get(ctx, :source_object_id)
    ab_id = Map.get(ctx, :ability_id)

    if is_integer(src_oid) and not is_nil(ab_id) do
      {:ok, TurnHistory.ability_resolution_count(state.turn_history, src_oid, ab_id)}
    else
      {:ok, 0}
    end
  end

  # CR 702.23b: use the live blocking assignments when the ability resolves.
  def eval_int_checked(state, :source_blocker_count, ctx, _env) do
    case state.combat do
      nil -> {:ok, 0}
      combat -> {:ok, length(Map.get(combat.blocked_by, Map.get(ctx, :source_object_id), []))}
    end
  end

  # CR 702.51c: Number of creatures that convoked this spell/permanent.
  def eval_int_checked(state, :convoked_count, ctx, _env) do
    ids = resolve_convoked_by(state, ctx)
    {:ok, length(ids)}
  end

  # CR 107.4h / CR 400.7d / CR 707.10: Amount of snow mana ({S}) spent to cast this spell/permanent.
  def eval_int_checked(state, :snow_mana_spent, ctx, _env) do
    {:ok, resolve_snow_mana_spent(state, ctx)}
  end

  def eval_int_checked(_state, :triggering_damage_amount, ctx, _env) do
    {:ok, TriggerAmounts.read(Map.get(ctx, :triggering_event), :triggering_damage_amount)}
  end

  def eval_int_checked(_state, :triggering_life_amount, ctx, _env) do
    {:ok, TriggerAmounts.read(Map.get(ctx, :triggering_event), :triggering_life_amount)}
  end

  def eval_int_checked(_state, :triggering_event_amount, ctx, _env) do
    {:ok, TriggerAmounts.read(Map.get(ctx, :triggering_event), :triggering_event_amount)}
  end

  def eval_int_checked(state, {:lki_counter_count, :self, kind}, ctx, _env)
      when is_binary(kind) do
    src_oid = Map.get(ctx, :source_object_id)

    # CR 608.2h: Use live object state while the object is still in its zone; fall back to LKI once departed.
    counters =
      case src_oid && Map.get(state.objects, src_oid) do
        %GameObject{counters: c} when is_map(c) ->
          c

        _ ->
          case lookup_lki(state, src_oid, ctx) do
            %LKI{counters: c} when is_map(c) -> c
            _ -> %{}
          end
      end

    {:ok, Map.get(counters, kind, 0)}
  end

  def eval_int_checked(_state, {:var_int, key}, _ctx, env) when is_atom(key) do
    case Variables.get(env, key) do
      n when is_integer(n) -> {:ok, n}
      _ -> {:ok, 0}
    end
  end

  # CR 601.2i / CR 702.40a: Count spells cast by `player_subj` (or `:any_player`,
  # including departed players) matching `pred` strictly before the triggering spell.
  def eval_int_checked(state, {:spells_cast_before_this_turn, player_subj, pred}, ctx, env) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      pids =
        if player_subj == :any_player do
          :any_player
        else
          MapSet.new(resolve_players(state, player_subj, ctx, env))
        end

      base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)
      norm_pred = Predicate.normalize(pred)

      cast_seq =
        case Map.get(ctx, :triggering_event) do
          %Events.CastSpell{cast_seq: seq} when is_integer(seq) -> seq
          _ -> :infinity
        end

      count =
        state.turn_history.spells_cast
        |> Enum.count(fn rec ->
          (pids == :any_player or MapSet.member?(pids, rec.player_id)) and
            (cast_seq == :infinity or rec.seq < cast_seq) and
            Predicate.matches_object?(
              rec.characteristics,
              norm_pred,
              Map.merge(base_ctx, %{zone: :stack, kind: rec.kind, object_id: rec.object_id})
            )
        end)

      {:ok, count}
    end
  end

  def eval_int_checked(_state, other, _ctx, _env) do
    raise ArgumentError, "unsupported value expression: #{inspect(other)}"
  end

  @doc """
  Evaluates numeric expression `expr` (`t:Preme.IR.Op.value_expr/0`) into an
  integer, coercing `:no_information` to `0`.
  """
  @spec eval_int(GameState.t(), Op.value_expr(), map(), map()) :: integer()
  def eval_int(state, expr, ctx, env \\ %{}) do
    case eval_int_checked(state, expr, ctx, env) do
      {:ok, n} -> n
      :no_information -> 0
    end
  end

  # --- Boolean condition evaluation ---

  @doc """
  Evaluates boolean condition `expr` (`t:Preme.IR.Op.cond_expr/0` or `nil`),
  returning `{:ok, boolean()}` or `:no_information` when evaluation requires
  information about an illegal target slot or variable (CR 608.2b).

  `nil` evaluates to `{:ok, true}` (unconditional). Compound `:and` / `:or`
  apply three-valued short-circuit logic (`{:ok, false}` short-circuits `:and`
  and `{:ok, true}` short-circuits `:or` even when another branch yields
  `:no_information`).

  Raises `ArgumentError` on unsupported condition shapes.
  """
  @spec eval_bool_checked(GameState.t(), Op.cond_expr() | nil, map(), map()) ::
          {:ok, boolean()} | :no_information
  def eval_bool_checked(state, expr, ctx, env \\ %{})
  # CR 702.112b. A new object in another zone cannot inherit this designation.
  def eval_bool_checked(state, :not_renowned, ctx, _env) do
    oid = ctx.source_object_id
    source = Map.get(state.objects, oid) || lookup_lki(state, oid, ctx)
    {:ok, match?(%{zone: :battlefield}, source) and not Map.get(source.meta, :renowned?, false)}
  end

  # CR 702.100a,c / 608.2h. Compare current characteristics on both checks.
  # If the entrant left, use its last battlefield values, not its entry values.
  def eval_bool_checked(state, :evolve_larger, ctx, _env) do
    chars = Map.get(ctx, :chars_map) || Characteristics.all(state)
    source = lookup_chars_or_lki(state, chars, ctx.source_object_id, ctx)
    entrant = triggering_object_id(ctx.triggering_subject, ctx.triggering_event)
    other = lookup_chars_or_lki(state, chars, entrant, ctx)

    larger? =
      not is_nil(source) and not is_nil(other) and
        :creature in source.types and :creature in other.types and
        (other.power > source.power or other.toughness > source.toughness)

    {:ok, larger?}
  end

  def eval_bool_checked(_state, nil, _ctx, _env), do: {:ok, true}
  def eval_bool_checked(_state, true, _ctx, _env), do: {:ok, true}
  def eval_bool_checked(_state, false, _ctx, _env), do: {:ok, false}

  # CR 603.4 / CR 608.2h / CR 702.33d: Check explicit ctx[:kicked?] (spells & ETB
  # replacements), else live source permanent's `kicked?`, else LKI fallback.
  def eval_bool_checked(state, {:paid_cost?, :kicker}, ctx, _env) do
    kicked? =
      cond do
        Map.has_key?(ctx, :kicked?) ->
          ctx.kicked? == true

        is_integer(Map.get(ctx, :source_object_id)) ->
          source_kicked?(state, ctx.source_object_id, ctx)

        true ->
          false
      end

    {:ok, kicked?}
  end

  # CR 608.2b / CR 608.2h / CR 702.33d: Check whether a referenced spell or permanent
  # (e.g., a targeted spell on the stack or a triggering spell) was kicked.
  def eval_bool_checked(state, {:paid_cost?, :kicker, :self}, ctx, _env) do
    eval_bool_checked(state, {:paid_cost?, :kicker}, ctx, %{})
  end

  def eval_bool_checked(state, {:paid_cost?, :kicker, subj}, ctx, env) do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      oids = lki_match_target_oids(state, subj, Map.get(ctx, :source_object_id), ctx, env)
      {:ok, Enum.any?(oids, &object_kicked?(state, &1, ctx))}
    end
  end

  def eval_bool_checked(_state, :was_cast, ctx, _env) do
    {:ok, Map.get(ctx, :cast?, false) == true}
  end

  def eval_bool_checked(_state, :was_cast_from_hand, ctx, _env) do
    {:ok,
     Map.get(ctx, :cast?, false) == true and Map.get(ctx, :cast_from_own_hand?, false) == true}
  end

  def eval_bool_checked(state, :was_foretold?, ctx, _env) do
    foretold? =
      cond do
        Map.has_key?(ctx, :was_foretold?) ->
          ctx.was_foretold? == true

        is_integer(Map.get(ctx, :source_object_id)) ->
          oid = ctx.source_object_id

          case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
            %GameObject{stack_data: %{was_foretold?: true}} -> true
            %{was_foretold?: true} -> true
            %{stack_data: %{was_foretold?: true}} -> true
            _ -> false
          end

        true ->
          false
      end

    {:ok, foretold?}
  end

  # CR 400.7d / 603.4: Read the original payment from the entry event on both checks,
  # including when the permanent has left before the ability resolves.
  def eval_bool_checked(_state, {:mana_spent_to_cast, type}, ctx, _env) do
    case Map.get(ctx, :triggering_event) do
      %Events.MoveZone{cast?: true} = move ->
        {:ok, type in Events.MoveZone.meta(move, :mana_types_spent, [])}

      _ ->
        {:ok, false}
    end
  end

  def eval_bool_checked(state, {:cast_from_zone, expected}, ctx, _env) do
    from_zone =
      cond do
        Map.has_key?(ctx, :cast_from_zone) ->
          ctx.cast_from_zone

        is_integer(Map.get(ctx, :source_object_id)) ->
          oid = ctx.source_object_id

          case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
            %GameObject{stack_data: %{cast_from_zone: z}} -> z
            %{cast_from_zone: z} -> z
            %{stack_data: %{cast_from_zone: z}} -> z
            _ -> nil
          end

        true ->
          nil
      end

    {:ok, from_zone == expected}
  end

  def eval_bool_checked(state, :is_suspended, ctx, _env) do
    src_oid = Map.get(ctx, :source_object_id)
    {:ok, is_integer(src_oid) and Characteristics.suspended?(state, src_oid)}
  end

  def eval_bool_checked(state, {:targets_match, pred}, ctx, _env) do
    norm_pred = Predicate.normalize(pred)
    chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)
    base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)

    refs =
      ctx
      |> Map.get(:targets, %{})
      |> Map.values()
      |> List.flatten()

    matched? = Enum.any?(refs, &target_ref_matches?(state, &1, chars_map, norm_pred, base_ctx))
    {:ok, matched?}
  end

  def eval_bool_checked(state, {:cmp, op, a, b}, ctx, env) do
    with {:ok, va} <- eval_int_checked(state, a, ctx, env),
         {:ok, vb} <- eval_int_checked(state, b, ctx, env) do
      {:ok, compare_ints(op, va, vb)}
    end
  end

  def eval_bool_checked(state, {:and, conds}, ctx, env) when is_list(conds) do
    Enum.reduce_while(conds, {:ok, true}, fn c, acc ->
      case eval_bool_checked(state, c, ctx, env) do
        {:ok, false} -> {:halt, {:ok, false}}
        {:ok, true} -> {:cont, acc}
        :no_information -> {:cont, :no_information}
      end
    end)
  end

  def eval_bool_checked(state, {:or, conds}, ctx, env) when is_list(conds) do
    Enum.reduce_while(conds, {:ok, false}, fn c, acc ->
      case eval_bool_checked(state, c, ctx, env) do
        {:ok, true} -> {:halt, {:ok, true}}
        {:ok, false} -> {:cont, acc}
        :no_information -> {:cont, :no_information}
      end
    end)
  end

  def eval_bool_checked(state, {:not, inner}, ctx, env) do
    with {:ok, b} <- eval_bool_checked(state, inner, ctx, env), do: {:ok, not b}
  end

  def eval_bool_checked(state, {:attacked_this_turn, player_subj}, ctx, env) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      res =
        state
        |> resolve_players(player_subj, ctx, env)
        |> Enum.any?(&TurnHistory.attacked_this_turn?(state.turn_history, &1))

      {:ok, res}
    end
  end

  # CR 119.4: Tracks gross life lost this turn (damage, direct loss, paying life);
  # never offset by life gain.
  def eval_bool_checked(state, {:lost_life_this_turn, player_subj}, ctx, env) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      res =
        state
        |> resolve_players(player_subj, ctx, env)
        |> Enum.any?(&(TurnHistory.life_lost(state.turn_history, &1) > 0))

      {:ok, res}
    end
  end

  def eval_bool_checked(state, :permanent_left_under_your_control, ctx, _env) do
    {:ok, TurnHistory.departure_count(state.turn_history, ctx.controller_id) > 0}
  end

  def eval_bool_checked(state, :creature_died_this_turn, _ctx, _env) do
    {:ok, TurnHistory.creature_died_this_turn?(state.turn_history)}
  end

  def eval_bool_checked(state, :any_opponent_has_no_cards_in_hand, ctx, _env) do
    ctrl = Map.get(ctx, :controller_id)

    has_empty? =
      state
      |> GameState.apnap_order(include_lost?: false)
      |> Enum.reject(&(&1 == ctrl))
      |> Enum.any?(fn pid -> Zones.ids(state, {:hand, pid}) == [] end)

    {:ok, has_empty?}
  end

  # CR 102.2: Multiplayer existential check over active opponents or all active players.
  def eval_bool_checked(state, {:any_player_satisfies, scope, pcond}, ctx, _env)
      when scope in [:opponent, :any_player] do
    ctrl = Map.get(ctx, :controller_id)

    candidates =
      state
      |> GameState.active_players()
      |> then(fn pids ->
        if scope == :opponent, do: Enum.reject(pids, &(&1 == ctrl)), else: pids
      end)

    {:ok, Enum.any?(candidates, &eval_player_cond(state, &1, ctrl, pcond, ctx))}
  end

  # CR 506.8a, d, e, g. Only the first combat matters, including
  # a declaration of zero attackers. Skipping combat ends the window
  # as the precombat main phase ends.
  def eval_bool_checked(state, :before_your_attackers, ctx, env) do
    with {:ok, true} <- eval_bool_checked(state, :during_your_turn, ctx, env) do
      early = state.phase in [:beginning, :precombat_main] or state.step == :beginning_of_combat
      {:ok, early and not Map.get(state.turn_history, :attack_window_closed?, false)}
    end
  end

  def eval_bool_checked(state, :during_your_upkeep, ctx, env) do
    with {:ok, true} <- eval_bool_checked(state, :during_your_turn, ctx, env) do
      {:ok, state.step == :upkeep}
    end
  end

  def eval_bool_checked(state, :during_your_turn, ctx, _env) do
    ctrl = Map.get(ctx, :controller_id)
    {:ok, not is_nil(ctrl) and state.active_player_id == ctrl}
  end

  # CR 702.30a / CR 603.4: Intervening-if condition for echo: true iff the source
  # permanent came under `ctrl`'s control since the beginning of `ctrl`'s last upkeep.
  def eval_bool_checked(state, :came_under_control_since_last_upkeep, ctx, _env) do
    src_oid = Map.get(ctx, :source_object_id)
    ctrl = Map.get(ctx, :controller_id)

    obj =
      if is_integer(src_oid),
        do: Map.get(state.objects, src_oid) || lookup_lki(state, src_oid, ctx),
        else: nil

    player = ctrl && Map.get(state.players, ctrl)
    acq_u = obj && Map.get(obj.control_acquired_at_upkeep || %{}, ctrl)
    {:ok, is_integer(acq_u) and not is_nil(player) and acq_u >= player.upkeeps_begun - 1}
  end

  def eval_bool_checked(state, {:exists, subj}, ctx, env) do
    if illegal_target_slot?(subj, ctx, env) do
      :no_information
    else
      {:ok, resolve_refs(state, subj, ctx, env) != []}
    end
  end

  # CR 608.2b / CR 608.2h / CR 611.3a: Live-object characteristic and status test.
  # Reads from `ctx[:chars_map]` (such as the working layer map inside `Preme.Layers`)
  # when present to avoid re-entering `Characteristics.get/2`, and returns
  # `:no_information` whenever `subj` or `pred` depends on an illegal target slot.
  def eval_bool_checked(state, {:matches, subj, pred}, ctx, env) do
    if illegal_target_slot?(subj, ctx, env) or predicate_has_illegal_target_slot?(pred, ctx, env) do
      :no_information
    else
      src = Map.get(ctx, :source_object_id)
      chars_map = Map.get(ctx, :chars_map)
      norm_pred = Predicate.normalize(pred)
      base_ctx = match_base_ctx(state, src, ctx)
      host_oid = attached_source_host_oid(state, src, ctx)
      oids = live_match_object_ids(state, subj, src, ctx, env)

      matched? =
        Enum.any?(
          oids,
          &live_object_matches?(state, &1, chars_map, norm_pred, base_ctx, host_oid)
        )

      {:ok, matched?}
    end
  end

  # CR 603.10a / CR 608.2h: Characteristic and status test that reads live object
  # characteristics while the object is still in its zone, falling back to
  # last-known information once it has departed.
  def eval_bool_checked(state, {:lki_matches, subj, pred}, ctx, env) do
    if illegal_target_slot?(subj, ctx, env) or predicate_has_illegal_target_slot?(pred, ctx, env) do
      :no_information
    else
      src = Map.get(ctx, :source_object_id)
      target_oids = lki_match_target_oids(state, subj, src, ctx, env)
      eval_lki_match_for_oids(state, target_oids, Predicate.normalize(pred), src, ctx)
    end
  end

  # CR 608.2h: Inspect cards moved by a bound `:move_zone` batch (either `:before` via LKI
  # for "If it was a creature card" or `:after` via live characteristics with LKI fallback
  # for "If it's a Zombie card").
  def eval_bool_checked(state, {:moved_matches?, {:var, key}, pred, when_tag}, ctx, env)
      when is_atom(key) and when_tag in [:before, :after] do
    evs = Variables.get(env, key, [])

    matched? =
      if is_list(evs) do
        base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)
        norm_pred = Predicate.normalize(pred)

        chars_map =
          if when_tag == :after,
            do: Map.get(ctx, :chars_map) || Characteristics.all(state),
            else: nil

        evs
        |> Enum.filter(&match?(%Events.MoveZone{}, &1))
        |> Enum.any?(&move_event_matches?(state, &1, when_tag, chars_map, norm_pred, base_ctx))
      else
        false
      end

    {:ok, matched?}
  end

  # CR 701.21a / CR 110.1 / CR 111.6 / CR 608.2b: Checks whether `player_subj` sacrificed any
  # permanent (including a token) in the bound sacrifice batch.
  def eval_bool_checked(state, {:player_sacrificed?, {:var, key}, player_subj}, ctx, env)
      when is_atom(key) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      evs = Variables.get(env, key, [])
      pids = MapSet.new(resolve_players(state, player_subj, ctx, env))
      sacrificed? = is_list(evs) and Enum.any?(evs, &sacrifice_event_by_player?(state, &1, pids))
      {:ok, sacrificed?}
    end
  end

  def eval_bool_checked(_state, other, _ctx, _env) do
    raise ArgumentError, "unsupported condition expression: #{inspect(other)}"
  end

  @doc """
  Evaluates boolean condition `expr` (`t:Preme.IR.Op.cond_expr/0` or `nil`)
  into a boolean, coercing `:no_information` to `false`.
  """
  @spec eval_bool(GameState.t(), Op.cond_expr() | nil, map(), map()) :: boolean()
  def eval_bool(state, expr, ctx, env \\ %{}) do
    case eval_bool_checked(state, expr, ctx, env) do
      {:ok, b} -> b
      :no_information -> false
    end
  end

  defp fetch_live_chars(state, nil, oid), do: Characteristics.get(state, oid)

  defp fetch_live_chars(state, chars_map, oid) when is_map(chars_map) do
    case Map.fetch(chars_map, oid) do
      {:ok, chars} ->
        {:ok, chars}

      :error ->
        case Map.get(state.objects, oid) do
          %GameObject{} = obj -> {:ok, Preme.Layers.fast_characteristics(obj)}
          _ -> {:error, {:unknown_object, oid}}
        end
    end
  end

  # --- Subject Resolution ---

  defp do_resolve_refs(_state, nil, _ctx, _env), do: []

  defp do_resolve_refs(_state, :self, ctx, _env) do
    case Map.get(ctx, :source_object_id) do
      oid when is_integer(oid) -> [{:object, oid}]
      _ -> []
    end
  end

  defp do_resolve_refs(_state, :grantor, ctx, _env) do
    case Map.get(ctx, :from_object_id) do
      oid when is_integer(oid) -> [{:object, oid}]
      _ -> []
    end
  end

  # CR 303.4m / CR 608.2h / CR 303.4c: "Enchanted [object or player]" refers to whatever
  # object or player the permanent is attached to (or, via LKI if the permanent left the
  # battlefield, was attached to) — regardless of whether the host is still a creature.
  # Preserves a departed host's object_id so LKI-reading callers (`controller_of`, `owner_of`,
  # `deal_damage_from`, `copy_of`, `object_stat`) and CR 400.7j zone-move trackers work, while
  # live-only resolvers (`resolve_live_refs/4`, `resolve_objects/4`) drop departed objects.
  defp do_resolve_refs(state, :enchanted_object, ctx, _env) do
    case attached_source_host_ref(state, Map.get(ctx, :source_object_id), ctx) do
      oid when is_integer(oid) ->
        [{:object, oid}]

      {:player, pid} ->
        if Player.live?(state.players, pid),
          do: [{:player, pid}],
          else: []

      _ ->
        []
    end
  end

  # CR 301.5f / CR 608.2h: "Equipped creature" refers to whatever creature the permanent
  # is attached to (or, via LKI if the permanent left the battlefield, was attached to),
  # requiring the host to be a creature (live characteristics if still on the battlefield,
  # or LKI if the host itself departed its zone).
  defp do_resolve_refs(state, :equipped_creature, ctx, _env) do
    case attached_source_host_ref(state, Map.get(ctx, :source_object_id), ctx) do
      oid when is_integer(oid) ->
        if host_is_creature?(state, oid, ctx), do: [{:object, oid}], else: []

      _ ->
        []
    end
  end

  defp do_resolve_refs(_state, :controller, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil -> []
      pid -> [{:player, pid}]
    end
  end

  defp do_resolve_refs(state, :owner, ctx, _env) do
    owner =
      Map.get(ctx, :owner_id) ||
        case Map.get(ctx, :source_object_id) do
          oid when is_integer(oid) ->
            case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
              %{owner_id: o} -> o
              _ -> nil
            end

          _ ->
            nil
        end

    if owner != nil, do: [{:player, owner}], else: []
  end

  defp do_resolve_refs(state, :active_player, _ctx, _env) do
    if state.active_player_id != nil, do: [{:player, state.active_player_id}], else: []
  end

  defp do_resolve_refs(state, :each_player, _ctx, _env) do
    state
    |> GameState.apnap_order()
    |> Enum.map(&{:player, &1})
  end

  defp do_resolve_refs(state, :each_opponent, ctx, _env) do
    ctrl = Map.get(ctx, :controller_id)

    state
    |> GameState.apnap_order()
    |> Enum.reject(&(&1 == ctrl))
    |> Enum.map(&{:player, &1})
  end

  defp do_resolve_refs(state, {:players_matching, scope, pcond}, ctx, _env)
       when scope in [:opponent, :any_player] do
    ctrl = Map.get(ctx, :controller_id)

    state
    |> GameState.apnap_order()
    |> then(fn pids ->
      if scope == :opponent, do: Enum.reject(pids, &(&1 == ctrl)), else: pids
    end)
    |> Enum.filter(&eval_player_cond(state, &1, ctrl, pcond, ctx))
    |> Enum.map(&{:player, &1})
  end

  defp do_resolve_refs(_state, {:player_list, pids}, _ctx, _env) when is_list(pids) do
    Enum.map(pids, &{:player, &1})
  end

  # CR 608.2b: Read only legal targets bound for `slot_id` (illegal targets are excluded).
  defp do_resolve_refs(_state, {:slot, slot_id}, ctx, _env) when is_atom(slot_id) do
    case Map.get(ctx, :targets) do
      %{^slot_id => refs} when is_list(refs) -> refs
      _ -> []
    end
  end

  defp do_resolve_refs(state, :your_top_card, ctx, _env) do
    case Zones.ids(state, {:library, Map.get(ctx, :controller_id)}) do
      [oid | _] -> [{:object, oid}]
      [] -> []
    end
  end

  defp do_resolve_refs(_state, :triggering_object, ctx, _env) do
    case triggering_object_id(Map.get(ctx, :triggering_subject), Map.get(ctx, :triggering_event)) do
      oid when is_integer(oid) -> [{:object, oid}]
      _ -> []
    end
  end

  defp do_resolve_refs(state, :triggering_player, ctx, _env) do
    case eval_triggering_player_id(state, ctx) do
      nil -> []
      pid -> [{:player, pid}]
    end
  end

  defp do_resolve_refs(state, {:objects_in, :battlefield, pred}, ctx, env) do
    bf_objs = Zones.objects(state, :battlefield)

    case {bf_objs, prune_illegal_predicate_branches(pred, ctx, env)} do
      {[], _} ->
        []

      {_, :illegal} ->
        []

      {objs, {:ok, pruned_pred}} ->
        chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)
        src_oid = Map.get(ctx, :source_object_id)

        base_ctx = %{
          controller_id: Map.get(ctx, :controller_id),
          source_object_id: src_oid,
          source_entity_id: Map.get(ctx, :source_entity_id),
          triggering_player_id: eval_triggering_player_id(state, ctx),
          choices: effective_choices(state, src_oid, ctx),
          x_value: Map.get(ctx, :x_value),
          targets: Map.get(ctx, :targets, %{}),
          combat_damaged_players: combat_damaged_players_for(state, src_oid),
          resolved_objects: resolve_predicate_object_refs(state, pruned_pred, ctx, env, chars_map)
        }

        host_oid = attached_source_host_oid(state, src_oid, ctx)

        Enum.flat_map(
          objs,
          &match_battlefield_object(state, &1, chars_map, pruned_pred, base_ctx, host_oid)
        )
    end
  end

  defp do_resolve_refs(state, {:objects_in, :your_graveyard, pred}, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil ->
        []

      obs_ctrl ->
        filter_graveyard_objects(state, Zones.objects(state, {:graveyard, obs_ctrl}), pred, ctx)
    end
  end

  defp do_resolve_refs(state, {:objects_in, :all_graveyards, pred}, ctx, _env) do
    gy_objs =
      state
      |> GameState.apnap_order()
      |> Enum.flat_map(&Zones.objects(state, {:graveyard, &1}))

    filter_graveyard_objects(state, gy_objs, pred, ctx)
  end

  defp do_resolve_refs(state, {:objects_in, :opponents_graveyards, pred}, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil ->
        []

      obs_ctrl ->
        gy_objs =
          state
          |> GameState.apnap_order()
          |> Enum.reject(&(&1 == obs_ctrl))
          |> Enum.flat_map(&Zones.objects(state, {:graveyard, &1}))

        filter_graveyard_objects(state, gy_objs, pred, ctx)
    end
  end

  # CR 608.2h: Pre-departure object_ids of permanents sacrificed as an activation cost.
  defp do_resolve_refs(_state, :sacrificed_cost_object, ctx, _env) do
    ctx
    |> Map.get(:sacrificed_cost_objects, [])
    |> List.wrap()
    |> Enum.filter(&is_integer/1)
    |> Enum.map(&{:object, &1})
  end

  # CR 702.51c: Creatures that convoked the source spell/permanent (still live on battlefield).
  defp do_resolve_refs(state, :convoking_creatures, ctx, _env) do
    state
    |> resolve_convoked_by(ctx)
    |> Enum.filter(&match?(%GameObject{zone: :battlefield}, Map.get(state.objects, &1)))
    |> Enum.map(&{:object, &1})
  end

  defp do_resolve_refs(state, {:objects_in, {:graveyard_of, player_subj}, pred}, ctx, env) do
    gy_objs =
      state
      |> resolve_players(player_subj, ctx, env)
      |> Enum.flat_map(&Zones.objects(state, {:graveyard, &1}))

    filter_graveyard_objects(state, gy_objs, pred, ctx)
  end

  defp do_resolve_refs(state, {:objects_in, :your_hand, pred}, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil ->
        []

      obs_ctrl ->
        filter_graveyard_objects(state, Zones.objects(state, {:hand, obs_ctrl}), pred, ctx)
    end
  end

  defp do_resolve_refs(state, {:objects_in, :opponents_hands, pred}, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil ->
        []

      obs_ctrl ->
        hand_objs =
          state
          |> GameState.apnap_order()
          |> Enum.reject(&(&1 == obs_ctrl))
          |> Enum.flat_map(&Zones.objects(state, {:hand, &1}))

        filter_graveyard_objects(state, hand_objs, pred, ctx)
    end
  end

  defp do_resolve_refs(state, {:objects_in, {:hand_of, player_subj}, pred}, ctx, env) do
    hand_objs =
      state
      |> resolve_players(player_subj, ctx, env)
      |> Enum.flat_map(&Zones.objects(state, {:hand, &1}))

    filter_graveyard_objects(state, hand_objs, pred, ctx)
  end

  defp do_resolve_refs(state, {:objects_in, :exile, pred}, ctx, _env) do
    filter_graveyard_objects(state, Zones.objects(state, :exile), pred, ctx)
  end

  defp do_resolve_refs(state, {:objects_in, :battlefield_and_exile, pred}, ctx, env) do
    do_resolve_refs(state, {:objects_in, :battlefield, pred}, ctx, env) ++
      do_resolve_refs(state, {:objects_in, :exile, pred}, ctx, env)
  end

  defp do_resolve_refs(state, {:objects_in, :your_library, pred}, ctx, _env) do
    case Map.get(ctx, :controller_id) do
      nil ->
        []

      obs_ctrl ->
        filter_graveyard_objects(state, Zones.objects(state, {:library, obs_ctrl}), pred, ctx)
    end
  end

  defp do_resolve_refs(state, {:objects_in, :stack, pred}, ctx, _env) do
    filter_graveyard_objects(state, Zones.objects(state, :stack), pred, ctx)
  end

  defp do_resolve_refs(state, {:objects_in, :command, pred}, ctx, _env) do
    filter_graveyard_objects(state, Zones.objects(state, :command), pred, ctx)
  end

  defp do_resolve_refs(state, {:exclude_var, inner_subj, {:var, key}}, ctx, env)
       when is_atom(key) do
    excluded_oids =
      case Variables.get(env, key) do
        evs when is_list(evs) ->
          Enum.flat_map(evs, fn
            %Events.CreateToken{object_ids: oids} -> oids
            %Events.MoveZone{new_object_id: oid} when is_integer(oid) -> [oid]
            oid when is_integer(oid) -> [oid]
            {:object, oid} when is_integer(oid) -> [oid]
            _ -> []
          end)
          |> MapSet.new(&follow_effect_zone_moves_or_self(state, &1, env))

        _ ->
          MapSet.new()
      end

    state
    |> do_resolve_refs(inner_subj, ctx, env)
    |> Enum.reject(fn
      {:object, oid} ->
        MapSet.member?(excluded_oids, follow_effect_zone_moves_or_self(state, oid, env))

      _ ->
        false
    end)
  end

  defp do_resolve_refs(_state, {:created_tokens, {:var, key}}, _ctx, env) when is_atom(key) do
    case Variables.get(env, key) do
      evs when is_list(evs) ->
        Enum.flat_map(evs, fn
          %Events.CreateToken{object_ids: oids} when is_list(oids) ->
            Enum.map(oids, &{:object, &1})

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  defp do_resolve_refs(state, {:linked_exiled, :self}, ctx, _env) do
    src_oid = Map.get(ctx, :source_object_id)

    linked_ids =
      case src_oid && Map.get(state.objects, src_oid) do
        %GameObject{linked_exiled_ids: ids} when is_list(ids) ->
          ids

        _ ->
          case lookup_lki(state, src_oid, ctx) do
            %LKI{linked_exiled_ids: ids} when is_list(ids) -> ids
            _ -> []
          end
      end

    # CR 406.6 / CR 607.2a / CR 400.7: Only objects still in `:exile` remain linked.
    linked_ids
    |> Enum.filter(&match?(%GameObject{zone: :exile}, Map.get(state.objects, &1)))
    |> Enum.map(&{:object, &1})
  end

  defp do_resolve_refs(_state, {:tracked, :all}, ctx, _env) do
    ctx
    |> Map.get(:tracked_object_ids, [])
    |> Enum.filter(&is_integer/1)
    |> Enum.map(&{:object, &1})
  end

  defp do_resolve_refs(_state, {:tracked, idx}, ctx, _env) when is_integer(idx) and idx >= 0 do
    case Enum.at(Map.get(ctx, :tracked_object_ids, []), idx) do
      oid when is_integer(oid) -> [{:object, oid}]
      _ -> []
    end
  end

  defp do_resolve_refs(_state, {:var, key}, _ctx, env) when is_atom(key) do
    case Variables.get(env, key) do
      list when is_list(list) ->
        Enum.flat_map(list, fn
          {:object, oid} when is_integer(oid) -> [{:object, oid}]
          {:player, pid} -> [{:player, pid}]
          oid when is_integer(oid) -> [{:object, oid}]
          %Events.MoveZone{new_object_id: noid} when is_integer(noid) -> [{:object, noid}]
          _ -> []
        end)

      _ ->
        []
    end
  end

  defp do_resolve_refs(state, {:controller_of, inner}, ctx, env) do
    state
    |> do_resolve_refs(inner, ctx, env)
    |> Enum.flat_map(fn
      {:player, pid} ->
        [{:player, pid}]

      {:object, oid} ->
        case lookup_controller_id(state, oid, ctx) do
          nil -> []
          pid -> [{:player, pid}]
        end
    end)
  end

  defp do_resolve_refs(state, {:owner_of, inner}, ctx, env) do
    state
    |> do_resolve_refs(inner, ctx, env)
    |> Enum.flat_map(fn
      {:player, pid} ->
        [{:player, pid}]

      {:object, oid} ->
        case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
          %{owner_id: pid} when not is_nil(pid) -> [{:player, pid}]
          _ -> []
        end
    end)
  end

  defp do_resolve_refs(_state, other, _ctx, _env) do
    raise ArgumentError, "unsupported subject expression: #{inspect(other)}"
  end

  # --- Triggering object & player extraction ---

  # CR 603.3d / CR 608.2b: Shared triggering-player resolver used by `Preme.Triggers.Queue`
  # and `Preme.IR.Eval` (`:triggering_player`). Inspects `triggering_subject` first, then
  # falls back to `triggering_event` (e.g. `DealDamage.target`, `BecomesTargeted`,
  # `DeclareAttackers`, `MoveZone` LKI controller, `StepChanged`).
  @doc false
  @spec resolve_triggering_player_id(GameState.t(), term(), term(), map()) :: Player.id() | nil
  def resolve_triggering_player_id(state, triggering_subject, triggering_event, ctx \\ %{}) do
    case triggering_subject do
      {:player, pid} when not is_nil(pid) -> pid
      _ -> extract_event_player(state, triggering_event, ctx)
    end
  end

  @doc """
  Returns the `object_id` named by a trigger occurrence's subject and event
  (CR 603.2, CR 400.7)—the object that `:triggering_object` resolves to when
  the triggered ability resolves.

  Returns `nil` when the trigger event names no single object: player-only
  events (`:life_gained`, `:draws_card`, etc.), aggregated `:sacrificed_batch`
  and `{:attacks_with_count, n}` triggers (whose `triggering_subject` is a
  player), and synthetic contexts without an extractable event object.
  `%Preme.Events.CardForetold{}` is the sole player-subject exception because
  the event identifies both the player and the foretold card.
  """
  @spec triggering_object_id(term(), term()) :: GameObject.object_id() | nil
  def triggering_object_id({:object, oid}, _triggering_event) when is_integer(oid), do: oid

  def triggering_object_id({:player, pid}, %Events.CardForetold{player_id: pid, object_id: oid})
      when is_integer(oid), do: oid

  def triggering_object_id({:player, _pid}, _triggering_event), do: nil

  def triggering_object_id(_triggering_subject, triggering_event),
    do: extract_event_object(triggering_event)

  # Internal helper preferring an already-resolved `ctx[:triggering_player_id]` before
  # delegating to `resolve_triggering_player_id/4`.
  @doc false
  @spec eval_triggering_player_id(GameState.t(), map()) :: Player.id() | nil
  def eval_triggering_player_id(state, ctx) do
    Map.get(ctx, :triggering_player_id) ||
      resolve_triggering_player_id(
        state,
        Map.get(ctx, :triggering_subject),
        Map.get(ctx, :triggering_event),
        ctx
      )
  end

  defp lookup_controller_id(state, oid, ctx) do
    case fetch_live_chars(state, Map.get(ctx, :chars_map), oid) do
      {:ok, %{controller_id: ctrl}} ->
        ctrl

      {:error, _} ->
        case lookup_lki(state, oid, ctx) do
          %{characteristics: %{controller_id: ctrl}} -> ctrl
          _ -> nil
        end
    end
  end

  defp apply_int_op(:add, a, b), do: a + b
  defp apply_int_op(:sub, a, b), do: a - b
  defp apply_int_op(:mul, a, b), do: a * b
  defp apply_int_op(:min, a, b), do: min(a, b)
  defp apply_int_op(:max, a, b), do: max(a, b)

  # --- Illegal-target propagation & LKI info tracking ---

  # CR 608.2b: Used by `Preme.Effects.Bindings.bind_objects/5` and internal evaluators
  # to detect whether a subject expression depends on an illegal target slot or variable.
  @doc false
  @spec illegal_target_subject?(term(), map(), map()) :: boolean()
  def illegal_target_subject?(subj, ctx, env \\ %{}), do: illegal_target_slot?(subj, ctx, env)

  defp illegal_target_slot?({:slot, slot_id}, ctx, _env) when is_atom(slot_id) do
    legal = get_in(ctx, [:targets, slot_id]) || []
    illegal = get_in(ctx, [:illegal_targets, slot_id]) || []
    legal == [] and illegal != []
  end

  defp illegal_target_slot?({:var, var}, _ctx, env) when is_atom(var) do
    MapSet.member?(Map.get(env, :"$illegal_vars", MapSet.new()), var)
  end

  defp illegal_target_slot?({:controller_of, inner}, ctx, env),
    do: illegal_target_slot?(inner, ctx, env)

  defp illegal_target_slot?({:owner_of, inner}, ctx, env),
    do: illegal_target_slot?(inner, ctx, env)

  defp illegal_target_slot?({:exclude_var, inner, _}, ctx, env),
    do: illegal_target_slot?(inner, ctx, env)

  defp illegal_target_slot?({:objects_in, {zone_tag, player_subj}, pred}, ctx, env)
       when zone_tag in [:graveyard_of, :hand_of] do
    illegal_target_slot?(player_subj, ctx, env) or
      prune_illegal_predicate_branches(pred, ctx, env) == :illegal
  end

  defp illegal_target_slot?({:objects_in, _zone, pred}, ctx, env) do
    prune_illegal_predicate_branches(pred, ctx, env) == :illegal
  end

  defp illegal_target_slot?(_subj, _ctx, _env), do: false

  # CR 608.2b: Inside an `:objects_in` query, an illegal target slot invalidates any
  # atomic comparison or `:and`/`:not` branch depending on it, while inside `:or` only
  # the illegal branch(es) are dropped so surviving legal branches (such as `:self` in
  # "Return {SELF} and target creature to their owner's hand") still resolve.
  defp prune_illegal_predicate_branches({:controller, ref}, ctx, env) do
    if illegal_target_slot?(ref, ctx, env), do: :illegal, else: {:ok, {:controller, ref}}
  end

  defp prune_illegal_predicate_branches({tag, ref}, ctx, env)
       when tag in [:same_object, :same_name_as] do
    if illegal_target_slot?(ref, ctx, env), do: :illegal, else: {:ok, {tag, ref}}
  end

  defp prune_illegal_predicate_branches({tag, id}, ctx, env)
       when tag in [:attached_to_slot, :not_in_slot] and is_atom(id) do
    if illegal_target_slot?({:slot, id}, ctx, env), do: :illegal, else: {:ok, {tag, id}}
  end

  defp prune_illegal_predicate_branches({:and, list}, ctx, env) when is_list(list) do
    prune_and_branches(list, ctx, env, [])
  end

  defp prune_illegal_predicate_branches({:or, list}, ctx, env) when is_list(list) do
    prune_or_branches(list, ctx, env)
  end

  defp prune_illegal_predicate_branches({:not, inner}, ctx, env) do
    case prune_illegal_predicate_branches(inner, ctx, env) do
      :illegal -> :illegal
      {:ok, pruned} -> {:ok, {:not, pruned}}
    end
  end

  defp prune_illegal_predicate_branches(pred, _ctx, _env), do: {:ok, pred}

  defp prune_and_branches([], _ctx, _env, acc), do: {:ok, {:and, Enum.reverse(acc)}}

  defp prune_and_branches([head | tail], ctx, env, acc) do
    case prune_illegal_predicate_branches(head, ctx, env) do
      :illegal -> :illegal
      {:ok, pruned} -> prune_and_branches(tail, ctx, env, [pruned | acc])
    end
  end

  defp prune_or_branches(list, ctx, env) do
    kept =
      Enum.flat_map(list, fn branch ->
        case prune_illegal_predicate_branches(branch, ctx, env) do
          {:ok, pruned} -> [pruned]
          :illegal -> []
        end
      end)

    case kept do
      [] -> :illegal
      [single] -> {:ok, single}
      many -> {:ok, {:or, many}}
    end
  end

  defp predicate_has_illegal_target_slot?({:controller, {:slot, id}}, ctx, env),
    do: illegal_target_slot?({:slot, id}, ctx, env)

  defp predicate_has_illegal_target_slot?({tag, {:slot, id}}, ctx, env)
       when tag in [:same_object, :same_name_as],
       do: illegal_target_slot?({:slot, id}, ctx, env)

  defp predicate_has_illegal_target_slot?({tag, id}, ctx, env)
       when tag in [:attached_to_slot, :not_in_slot] and is_atom(id),
       do: illegal_target_slot?({:slot, id}, ctx, env)

  defp predicate_has_illegal_target_slot?({op, list}, ctx, env)
       when op in [:and, :or] and is_list(list),
       do: Enum.any?(list, &predicate_has_illegal_target_slot?(&1, ctx, env))

  defp predicate_has_illegal_target_slot?({:not, inner}, ctx, env),
    do: predicate_has_illegal_target_slot?(inner, ctx, env)

  defp predicate_has_illegal_target_slot?(_pred, _ctx, _env), do: false

  # CR 608.2h / CR 400.7j: Follows same-effect moves into public zones via `env[:"$moved_objects"]`
  # and preserves departed object_ids so info-reading evaluators can read LKI.
  defp resolve_objects_for_info(state, subj, ctx, env) do
    for {:object, oid} <- resolve_refs(state, subj, ctx, env),
        do: follow_info_object_id(state, oid, env)
  end

  # CR 608.2h: When an effect asks for characteristics of an object that has
  # left the public zone it was expected to be in (battlefield, graveyard,
  # stack, exile, command), read its last-known information in that zone
  # rather than following zone moves into its destination zone (for example,
  # a face-down permanent destroyed has mana value 0 on the battlefield rather
  # than its printed mana value in the graveyard, and a countered X spell uses
  # its stack mana value rather than its graveyard mana value).
  defp follow_info_object_id(state, oid, env) do
    case Map.get(state.lki, oid) do
      %LKI{zone: z} ->
        if Zones.public?(z) do
          oid
        else
          follow_effect_zone_moves_or_self(state, oid, env)
        end

      _ ->
        follow_effect_zone_moves_or_self(state, oid, env)
    end
  end

  defp follow_effect_zone_moves_or_self(state, oid, env) do
    case follow_effect_zone_moves(state, oid, env) do
      {:ok, next_oid} -> next_oid
      :error -> oid
    end
  end

  defp compare_ints(:eq, a, b), do: a == b
  defp compare_ints(:neq, a, b), do: a != b
  defp compare_ints(:lt, a, b), do: a < b
  defp compare_ints(:lte, a, b), do: a <= b
  defp compare_ints(:gt, a, b), do: a > b
  defp compare_ints(:gte, a, b), do: a >= b

  defp read_object_stat(state, oid, {:counters, kind}, ctx) when is_binary(kind) do
    case Map.fetch(state.objects, oid) do
      {:ok, %GameObject{counters: counters}} ->
        Map.get(counters, kind, 0)

      :error ->
        case lookup_lki(state, oid, ctx) do
          %LKI{counters: counters} when is_map(counters) -> Map.get(counters, kind, 0)
          _ -> 0
        end
    end
  end

  defp read_object_stat(state, oid, stat, ctx)
       when stat in [:power, :toughness, :mana_value, :color_count] do
    chars =
      case fetch_live_chars(state, Map.get(ctx, :chars_map), oid) do
        {:ok, c} ->
          c

        {:error, _} ->
          case lookup_lki(state, oid, ctx) do
            %LKI{characteristics: c} -> c
            _ -> nil
          end
      end

    case {chars, stat} do
      {%{colors: colors}, :color_count} when is_list(colors) ->
        colors |> Enum.uniq() |> length()

      {%{}, stat} when stat in [:power, :toughness, :mana_value] ->
        val = Map.get(chars, stat)
        if is_integer(val), do: val, else: 0

      _ ->
        0
    end
  end

  defp read_object_stat(_state, _oid, stat, _ctx) do
    raise ArgumentError, "unsupported object stat: #{inspect(stat)}"
  end

  # CR 608.2h / CR 113.7a: Prefer `state.lki[oid]` (captured when the object actually
  # left the battlefield) over trigger-time `ctx.source_lki`.
  defp lookup_lki(state, oid, ctx) do
    case Map.get(state.lki, oid) do
      %LKI{} = lki ->
        lki

      _ ->
        if Map.get(ctx, :source_object_id) == oid and is_struct(Map.get(ctx, :source_lki), LKI) do
          ctx.source_lki
        else
          nil
        end
    end
  end

  defp extract_event_object(%Events.MoveZone{to: :battlefield, new_object_id: oid})
       when is_integer(oid),
       do: oid

  defp extract_event_object(%Events.CreateToken{object_ids: [oid]}), do: oid

  defp extract_event_object(%Events.MoveZone{from: :battlefield, object_id: oid})
       when is_integer(oid),
       do: oid

  defp extract_event_object(%Events.DeclareAttackers{attackers: attackers})
       when is_map(attackers) and map_size(attackers) == 1 do
    attackers |> Map.keys() |> hd()
  end

  defp extract_event_object(%Events.DealDamage{source_id: oid}) when is_integer(oid), do: oid

  defp extract_event_object(%{damage_received_by: oid}), do: oid

  defp extract_event_object(%{damage_batch: true, source_id: oid}) when is_integer(oid), do: oid

  # Older checkpoints stored the combat-only aggregate.
  defp extract_event_object(%{combat_damage_batch: true, source_id: oid}) when is_integer(oid),
    do: oid

  defp extract_event_object(%Events.TapPermanent{object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(%Events.DiscardCard{new_object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(%Events.CardCycled{new_object_id: oid}) when is_integer(oid), do: oid

  defp extract_event_object(%Events.BecomesTargeted{stack_object_id: oid}) when is_integer(oid),
    do: oid

  defp extract_event_object(%Events.CastSpell{object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(%Events.TurnedFaceUp{object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(%Events.BecamePlotted{object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(%Events.RemoveCounter{object_id: oid}) when is_integer(oid), do: oid
  defp extract_event_object(_), do: nil

  defp extract_event_player(_state, %Events.DealDamage{target: {:player, pid}}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.LifeChange{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.BecomesTargeted{controller_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.CastSpell{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.DiscardCard{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.CardCycled{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.DrawCard{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.ExploreCompleted{controller_id: pid}, _ctx), do: pid

  defp extract_event_player(_state, %Events.TurnedFaceUp{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  defp extract_event_player(_state, %Events.BecamePlotted{player_id: pid}, _ctx)
       when not is_nil(pid),
       do: pid

  # CR 603.10a: For a leaves-the-battlefield/dies trigger, "that player" is the object's
  # pre-departure effective controller from LKI (not its owner).
  defp extract_event_player(state, %event{object_id: old_oid, lki_snapshot: snap}, _ctx)
       when event in [Events.MoveZone, Events.CeaseToExist] and is_integer(old_oid) do
    case snap || Map.get(state.lki, old_oid) do
      %LKI{controller_id: ctrl} when not is_nil(ctrl) -> ctrl
      _ -> nil
    end
  end

  # CR 508.5: For an attack trigger narrowed to a single attacker, the referenced
  # player is the defending player (the attacked player or attacked permanent's controller).
  defp extract_event_player(state, %Events.DeclareAttackers{attackers: attackers}, ctx)
       when is_map(attackers) and map_size(attackers) == 1 do
    case attackers |> Map.values() |> hd() do
      {:player, def_pid} when not is_nil(def_pid) ->
        def_pid

      {:object, target_oid} when is_integer(target_oid) ->
        lookup_controller_id(state, target_oid, ctx)

      _ ->
        nil
    end
  end

  defp extract_event_player(state, %Events.StepChanged{}, _ctx), do: state.active_player_id
  defp extract_event_player(_state, _, _ctx), do: nil

  defp resolve_predicate_object_refs(state, pred, ctx, env, chars_map) do
    pred
    |> collect_pred_object_refs([])
    |> Enum.uniq()
    |> Enum.reduce(%{}, fn ref, acc ->
      case resolve_objects_for_info(state, ref, ctx, env) do
        [oid | _] ->
          name = lookup_object_name(state, chars_map, oid, ctx)
          Map.put(acc, ref, %{object_id: oid, name: name})

        [] ->
          acc
      end
    end)
  end

  defp collect_pred_object_refs({tag, ref}, acc) when tag in [:same_object, :same_name_as] do
    if is_integer(ref) or is_binary(ref), do: acc, else: [ref | acc]
  end

  defp collect_pred_object_refs({op, list}, acc) when op in [:and, :or] and is_list(list) do
    Enum.reduce(list, acc, &collect_pred_object_refs/2)
  end

  defp collect_pred_object_refs({:not, inner}, acc), do: collect_pred_object_refs(inner, acc)
  defp collect_pred_object_refs(_, acc), do: acc

  defp find_zone_change_destination_object(
         state,
         oid,
         %Events.MoveZone{object_id: oid, new_object_id: new_oid, to: dest_zone}
       )
       when is_integer(new_oid) do
    if public_zone?(dest_zone) do
      case Map.fetch(state.objects, new_oid) do
        {:ok, %GameObject{zone: ^dest_zone}} -> {:ok, new_oid}
        _ -> :error
      end
    else
      :error
    end
  end

  defp find_zone_change_destination_object(_state, _oid, _event), do: :error

  # CR 400.7k / CR 702.35c: A card discarded into exile via madness and subsequently put into
  # its owner's graveyard when the madness trigger resolves without casting can still be found
  # by effects referencing the discarded card.
  defp follow_madness_graveyard_link(
         %GameState{turn_history: %{madness_graveyard_links: links}} = state,
         oid
       )
       when is_map(links) do
    case Map.fetch(links, oid) do
      {:ok, gy_oid} ->
        if Map.has_key?(state.objects, gy_oid), do: {:ok, gy_oid}, else: :error

      :error ->
        :error
    end
  end

  defp resolve_convoked_by(state, ctx) do
    case Map.get(ctx, :convoked_by) do
      ids when is_list(ids) -> Enum.filter(ids, &is_integer/1)
      _ -> resolve_convoked_by_source(state, Map.get(ctx, :source_object_id), ctx)
    end
  end

  defp resolve_convoked_by_source(state, oid, ctx) when is_integer(oid) do
    case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
      %GameObject{stack_data: %{convoked_by: ids}} when is_list(ids) and ids != [] ->
        Enum.filter(ids, &is_integer/1)

      %{meta: %{convoked_by: ids}} when is_list(ids) ->
        Enum.filter(ids, &is_integer/1)

      %{convoked_by: ids} when is_list(ids) ->
        Enum.filter(ids, &is_integer/1)

      _ ->
        []
    end
  end

  defp resolve_convoked_by_source(_state, _oid, _ctx), do: []

  defp resolve_snow_mana_spent(state, ctx) do
    case Map.get(ctx, :snow_mana_spent) do
      n when is_integer(n) and n >= 0 -> n
      _ -> resolve_snow_mana_spent_source(state, Map.get(ctx, :source_object_id), ctx)
    end
  end

  defp resolve_snow_mana_spent_source(state, oid, ctx) when is_integer(oid) do
    case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
      %GameObject{stack_data: %{snow_mana_spent: n}} when is_integer(n) and n >= 0 -> n
      %{meta: %{snow_mana_spent: n}} when is_integer(n) and n >= 0 -> n
      %{snow_mana_spent: n} when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp resolve_snow_mana_spent_source(_state, _oid, _ctx), do: 0

  # CR 400.7j: If an earlier part of the same resolving effect moved an object to a
  # public zone (`env[:"$moved_objects"]`), other parts of that effect can find it.
  defp follow_effect_zone_moves(state, oid, env) when is_map(env) do
    case Map.get(env, :"$moved_objects") do
      moved when is_map(moved) and map_size(moved) > 0 ->
        do_follow_effect_moves(state, oid, moved, MapSet.new([oid]))

      _ ->
        :error
    end
  end

  defp do_follow_effect_moves(state, oid, moved, visited) do
    case Map.get(moved, oid) do
      nil ->
        :error

      next_oid ->
        cond do
          Map.has_key?(state.objects, next_oid) ->
            {:ok, next_oid}

          MapSet.member?(visited, next_oid) ->
            :error

          true ->
            do_follow_effect_moves(state, next_oid, moved, MapSet.put(visited, next_oid))
        end
    end
  end

  # CR 400.7f: An ability that triggers when an enchanted permanent leaves the battlefield
  # can find the new object its source Aura became in its owner's graveyard only if the Aura
  # went there at the same time (same simultaneous batch) or via the CR 704.5m SBA
  # (`:illegal_aura_attachment`).
  defp follow_aura_of_departed_permanent(state, oid, ctx) do
    with ^oid <- Map.get(ctx, :source_object_id),
         %Events.MoveZone{object_id: left_oid, from: :battlefield, batch_id: trig_batch} <-
           Map.get(ctx, :triggering_event),
         %{attached_to: ^left_oid} <- Map.get(ctx, :source_lki) || Map.get(state.lki, oid),
         {new_oid, %GameObject{}} <-
           Enum.find(state.objects, fn {_id, o} ->
             o.previous_object_id == oid and
               o.zone == {:graveyard, o.owner_id} and
               (o.meta.move_reason == :illegal_aura_attachment or
                  (not is_nil(trig_batch) and o.meta.move_batch_id == trig_batch))
           end) do
      {:ok, new_oid}
    else
      _ -> :error
    end
  end

  # CR 400.2: Public zones are battlefield, stack, graveyard, and exile.
  defp public_zone?(:battlefield), do: true
  defp public_zone?(:stack), do: true
  defp public_zone?(:exile), do: true
  defp public_zone?({:graveyard, _}), do: true
  defp public_zone?(_), do: false

  defp zone_matches_dest?({:graveyard, _}, :graveyard), do: true
  defp zone_matches_dest?(:exile, :exile), do: true
  defp zone_matches_dest?({:hand, _}, :hand), do: true
  defp zone_matches_dest?(:battlefield, :battlefield), do: true
  defp zone_matches_dest?(_, _), do: false

  defp target_ref_matches?(state, {:object, oid}, chars_map, norm_pred, base_ctx) do
    case Map.get(state.objects, oid) do
      %GameObject{} = obj ->
        chars = Map.get(chars_map, oid) || Preme.Layers.fast_characteristics(obj)

        pred_ctx =
          Predicate.context_for_object(
            obj,
            Map.merge(base_ctx, %{
              in_combat?:
                CombatState.attacking?(state.combat, oid) or
                  CombatState.blocking?(state.combat, oid),
              attacking?: CombatState.attacking?(state.combat, oid)
            })
          )

        Predicate.matches_object?(chars, norm_pred, pred_ctx)

      _ ->
        false
    end
  end

  defp target_ref_matches?(_state, {:player, pid}, _chars_map, norm_pred, base_ctx) do
    Predicate.matches_player?(pid, norm_pred, base_ctx)
  end

  defp target_ref_matches?(_state, _other, _chars_map, _norm_pred, _base_ctx), do: false

  defp moved_matches_predicate?(state, chars_map, oid, new_oid, pred, base_ctx) do
    case {is_integer(new_oid) && Map.get(state.objects, new_oid),
          is_integer(new_oid) && Map.get(chars_map, new_oid)} do
      {%GameObject{} = obj, %Characteristics{} = chars} ->
        pred_ctx = Predicate.context_for_object(obj, base_ctx)
        Predicate.matches_object?(chars, pred, pred_ctx)

      _ ->
        case Map.get(state.lki, oid) do
          %LKI{characteristics: chars} = lki ->
            pred_ctx = Predicate.context_for_object(lki, base_ctx)
            Predicate.matches_object?(chars, pred, pred_ctx)

          _ ->
            false
        end
    end
  end

  defp effective_choices(state, src_oid, ctx) do
    Map.merge(lookup_source_choices(state, src_oid, ctx), Map.get(ctx, :choices) || %{})
  end

  defp lookup_source_choices(state, src_oid, ctx) when is_integer(src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{choices: c} when is_map(c) and map_size(c) > 0 ->
        c

      _ ->
        case lookup_lki(state, src_oid, ctx) do
          %LKI{choices: c} when is_map(c) -> c
          _ -> %{}
        end
    end
  end

  defp lookup_source_choices(_state, _src_oid, _ctx), do: %{}

  defp combat_damaged_players_for(%GameState{turn_history: th}, src_oid)
       when is_integer(src_oid) do
    th.combat_damage_to_players
    |> Enum.reduce(MapSet.new(), fn
      {^src_oid, pid}, acc -> MapSet.put(acc, pid)
      _, acc -> acc
    end)
  end

  defp combat_damaged_players_for(_state, _src_oid), do: MapSet.new()

  defp eval_player_int_field(state, player_subj, field, default, ctx, env) do
    if illegal_target_slot?(player_subj, ctx, env) do
      :no_information
    else
      {:ok,
       lookup_player_int_field(
         state,
         resolve_players(state, player_subj, ctx, env),
         field,
         default
       )}
    end
  end

  defp lookup_player_int_field(state, [pid | _], field, default) do
    case Map.get(state.players, pid) do
      %Player{} = player -> Map.fetch!(player, field)
      _ -> default
    end
  end

  defp lookup_player_int_field(_state, _pids, _field, default), do: default

  defp destroyed_event_matches?(
         state,
         %Events.DestroyPermanent{object_id: oid, lki_snapshot: snap},
         norm_pred,
         base_ctx
       ) do
    case snap || Map.get(state.lki, oid) do
      %LKI{characteristics: chars} = lki ->
        pred_ctx = Predicate.context_for_object(lki, base_ctx)
        Predicate.matches_object?(chars, norm_pred, pred_ctx)

      _ ->
        false
    end
  end

  defp moved_lki_stat(state, %Events.MoveZone{object_id: oid, lki_snapshot: snap}, stat) do
    case snap || Map.get(state.lki, oid) do
      %LKI{characteristics: chars} ->
        val = Map.get(chars, stat)
        if is_integer(val), do: val, else: 0

      _ ->
        0
    end
  end

  defp object_distinct_value(state, chars_map, oid, key, ctx) do
    chars = lookup_chars_or_lki(state, chars_map, oid, ctx)

    case chars && Map.get(chars, key) do
      nil -> []
      # CR 201.2b: Objects with no name ("") do not have a name and cannot have different names.
      "" when key == :name -> []
      val -> [val]
    end
  end

  defp lookup_chars_or_lki(state, chars_map, oid, ctx) do
    case lookup_chars_or_fast(state, chars_map, oid) do
      nil ->
        case lookup_lki(state, oid, ctx) do
          %LKI{characteristics: chars} -> chars
          _ -> nil
        end

      chars ->
        chars
    end
  end

  defp lookup_chars_or_fast(state, chars_map, oid) do
    case Map.fetch(chars_map, oid) do
      {:ok, c} ->
        c

      :error ->
        case Map.get(state.objects, oid) do
          %GameObject{} = obj -> Preme.Layers.fast_characteristics(obj)
          _ -> nil
        end
    end
  end

  defp source_kicked?(state, src, ctx), do: object_kicked?(state, src, ctx)

  defp object_kicked?(state, oid, ctx) do
    case Map.get(state.objects, oid) || lookup_lki(state, oid, ctx) do
      %GameObject{zone: :stack, stack_data: %{kicked?: k}} -> k == true
      %GameObject{kicked?: k} -> k == true
      %LKI{zone: :stack, stack_data: %{kicked?: k}} -> k == true
      %LKI{kicked?: k} -> k == true
      _ -> false
    end
  end

  defp match_base_ctx(state, src, ctx) do
    %{
      controller_id: Map.get(ctx, :controller_id),
      source_object_id: src,
      source_entity_id: Map.get(ctx, :source_entity_id),
      triggering_player_id: eval_triggering_player_id(state, ctx),
      choices: effective_choices(state, src, ctx),
      x_value: Map.get(ctx, :x_value),
      targets: Map.get(ctx, :targets, %{})
    }
  end

  defp live_match_object_ids(state, :self, src, _ctx, _env) do
    if is_integer(src) and Map.has_key?(state.objects, src), do: [src], else: []
  end

  defp live_match_object_ids(state, other, _src, ctx, env) do
    resolve_objects(state, other, ctx, env)
  end

  defp live_object_matches?(state, oid, chars_map, norm_pred, base_ctx, host_oid) do
    with %GameObject{} = obj <- Map.get(state.objects, oid),
         {:ok, chars} <- fetch_live_chars(state, chars_map, oid) do
      pred_ctx =
        Predicate.context_for_object(
          obj,
          Map.merge(base_ctx, %{
            in_combat?:
              CombatState.attacking?(state.combat, oid) or
                CombatState.blocking?(state.combat, oid),
            attacking?: CombatState.attacking?(state.combat, oid),
            attached_to_source?: not is_nil(host_oid) and oid == host_oid
          })
        )

      Predicate.matches_object?(chars, norm_pred, pred_ctx)
    else
      _ -> false
    end
  end

  defp lki_match_target_oids(_state, :self, src, _ctx, _env) do
    if is_integer(src), do: [src], else: []
  end

  defp lki_match_target_oids(state, other, _src, ctx, env) do
    resolve_objects_for_info(state, other, ctx, env)
  end

  defp eval_lki_match_for_oids(_state, [], _norm_pred, _src, _ctx), do: {:ok, false}

  defp eval_lki_match_for_oids(state, target_oids, norm_pred, src, ctx) do
    Enum.reduce_while(target_oids, {:ok, false}, fn oid, acc ->
      case eval_lki_match_for_oid(state, oid, norm_pred, src, ctx) do
        {:ok, true} -> {:halt, {:ok, true}}
        :no_information -> {:cont, :no_information}
        {:ok, false} -> {:cont, acc}
      end
    end)
  end

  defp eval_lki_match_for_oid(state, target_oid, norm_pred, src, ctx) do
    base_ctx = match_base_ctx(state, src, ctx)
    host_oid = attached_source_host_oid(state, src, ctx)

    case target_oid && Map.get(state.objects, target_oid) do
      %GameObject{} = obj ->
        eval_live_lki_match(
          state,
          obj,
          target_oid,
          norm_pred,
          base_ctx,
          Map.get(ctx, :chars_map),
          host_oid
        )

      _ ->
        eval_departed_lki_match(state, target_oid, norm_pred, base_ctx, src, ctx, host_oid)
    end
  end

  defp eval_live_lki_match(state, obj, target_oid, norm_pred, base_ctx, chars_map, host_oid) do
    case fetch_live_chars(state, chars_map, target_oid) do
      {:ok, chars} ->
        pred_ctx =
          Predicate.context_for_object(
            obj,
            Map.merge(base_ctx, %{
              in_combat?:
                CombatState.attacking?(state.combat, target_oid) or
                  CombatState.blocking?(state.combat, target_oid),
              attacking?: LKI.attacking_in_state?(state, target_oid),
              attached_to_source?: not is_nil(host_oid) and target_oid == host_oid
            })
          )

        {:ok, Predicate.matches_object?(chars, norm_pred, pred_ctx)}

      {:error, _} ->
        :no_information
    end
  end

  defp eval_departed_lki_match(state, target_oid, norm_pred, base_ctx, src, ctx, host_oid) do
    lki =
      if target_oid == src do
        lookup_lki(state, src, ctx)
      else
        target_oid && Map.get(state.lki, target_oid)
      end

    case lki do
      %LKI{characteristics: chars} = l ->
        pred_ctx =
          Predicate.context_for_object(
            l,
            Map.merge(base_ctx, %{
              in_combat?: l.attacking? == true or l.blocking? == true,
              attacking?: l.attacking? == true,
              attached_to_source?: not is_nil(host_oid) and target_oid == host_oid
            })
          )

        {:ok, Predicate.matches_object?(chars, norm_pred, pred_ctx)}

      _ ->
        if is_nil(target_oid), do: {:ok, false}, else: :no_information
    end
  end

  defp move_event_matches?(
         state,
         %Events.MoveZone{object_id: oid, lki_snapshot: snap},
         :before,
         _chars_map,
         norm_pred,
         base_ctx
       ) do
    case snap || Map.get(state.lki, oid) do
      %LKI{characteristics: chars} = lki ->
        pred_ctx = Predicate.context_for_object(lki, base_ctx)
        Predicate.matches_object?(chars, norm_pred, pred_ctx)

      _ ->
        false
    end
  end

  defp move_event_matches?(
         state,
         %Events.MoveZone{object_id: oid, new_object_id: new_oid},
         :after,
         chars_map,
         norm_pred,
         base_ctx
       ) do
    moved_matches_predicate?(state, chars_map, oid, new_oid, norm_pred, base_ctx)
  end

  defp sacrifice_event_by_player?(
         state,
         %Events.MoveZone{reason: :sacrifice, object_id: oid, lki_snapshot: snap},
         pids
       ) do
    case snap || Map.get(state.lki, oid) do
      %LKI{characteristics: %{controller_id: ctrl}} -> MapSet.member?(pids, ctrl)
      _ -> false
    end
  end

  defp sacrifice_event_by_player?(_state, _ev, _pids), do: false

  defp match_battlefield_object(state, obj, chars_map, pred, base_ctx, host_oid) do
    case Map.fetch(chars_map, obj.object_id) do
      {:ok, chars} ->
        pred_ctx =
          Predicate.context_for_object(
            obj,
            Map.merge(base_ctx, %{
              in_combat?:
                CombatState.attacking?(state.combat, obj.object_id) or
                  CombatState.blocking?(state.combat, obj.object_id),
              attacking?: CombatState.attacking?(state.combat, obj.object_id),
              attached_to_source?: not is_nil(host_oid) and obj.object_id == host_oid
            })
          )

        if Predicate.matches_object?(chars, pred, pred_ctx),
          do: [{:object, obj.object_id}],
          else: []

      :error ->
        []
    end
  end

  defp filter_graveyard_objects(_state, [], _pred, _ctx), do: []

  defp filter_graveyard_objects(state, gy_objs, pred, ctx) do
    chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    base_ctx = match_base_ctx(state, Map.get(ctx, :source_object_id), ctx)
    Enum.flat_map(gy_objs, &match_graveyard_object(state, &1, chars_map, norm_pred, base_ctx))
  end

  defp match_graveyard_object(state, obj, chars_map, norm_pred, base_ctx) do
    chars =
      case Map.fetch(chars_map, obj.object_id) do
        {:ok, c} -> c
        :error -> Preme.Layers.fast_characteristics(obj)
      end

    pred_ctx =
      Predicate.context_for_object(
        obj,
        Map.put(
          base_ctx,
          :put_in_graveyard_this_turn?,
          TurnHistory.put_in_graveyard_this_turn?(state.turn_history, obj.object_id)
        )
      )

    if Predicate.matches_object?(chars, norm_pred, pred_ctx),
      do: [{:object, obj.object_id}],
      else: []
  end

  defp attached_source_host_oid(state, src_oid, ctx) do
    case attached_source_host_ref(state, src_oid, ctx) do
      oid when is_integer(oid) -> oid
      _ -> nil
    end
  end

  defp attached_source_host_ref(state, src_oid, ctx) when is_integer(src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield, attached_to: host_ref} ->
        host_ref

      _ ->
        case lookup_lki(state, src_oid, ctx) do
          %LKI{attached_to: host_ref} when not is_nil(host_ref) -> host_ref
          _ -> nil
        end
    end
  end

  defp attached_source_host_ref(_state, _src_oid, _ctx), do: nil

  defp host_is_creature?(state, oid, ctx) do
    case Map.get(state.objects, oid) do
      %GameObject{zone: :battlefield} ->
        case fetch_live_chars(state, Map.get(ctx, :chars_map), oid) do
          {:ok, %{types: types}} -> :creature in types
          _ -> false
        end

      %GameObject{} ->
        false

      nil ->
        case lookup_lki(state, oid, ctx) do
          %LKI{zone: :battlefield, characteristics: %{types: types}} -> :creature in types
          _ -> false
        end
    end
  end

  defp lookup_object_name(state, chars_map, oid, ctx) do
    case Map.fetch(chars_map, oid) do
      {:ok, %{name: n}} -> n
      :error -> lookup_fallback_object_name(state, oid, ctx)
    end
  end

  defp lookup_fallback_object_name(state, oid, ctx) do
    case Map.get(state.objects, oid) do
      %GameObject{} = obj ->
        Preme.Layers.fast_characteristics(obj).name

      nil ->
        case lookup_lki(state, oid, ctx) do
          %LKI{characteristics: %{name: n}} -> n
          _ -> nil
        end
    end
  end

  defp eval_player_cond(state, pid, _ctrl, {:life_cmp, op, n}, _ctx) do
    case Map.get(state.players, pid) do
      %Player{life: life} -> compare_ints(op, life, n)
      _ -> false
    end
  end

  defp eval_player_cond(state, pid, _ctrl, {:player_counter_cmp, kind, op, n}, _ctx) do
    case Map.get(state.players, pid) do
      %Player{counters: counters} -> compare_ints(op, Map.get(counters || %{}, kind, 0), n)
      _ -> false
    end
  end

  defp eval_player_cond(state, pid, _ctrl, {:zone_count_cmp, zone_kind, op, n}, _ctx) do
    count = length(Zones.ids(state, {zone_kind, pid}))
    compare_ints(op, count, n)
  end

  defp eval_player_cond(state, pid, _ctrl, {:controls_count_cmp, pred, op, n}, ctx) do
    count = count_controlled_matching(state, pid, pred, ctx)
    compare_ints(op, count, n)
  end

  defp eval_player_cond(state, pid, ctrl, {:controls_more_than_controller, pred}, ctx) do
    if is_nil(ctrl) do
      false
    else
      count_controlled_matching(state, pid, pred, ctx) >
        count_controlled_matching(state, ctrl, pred, ctx)
    end
  end

  defp eval_player_cond(state, pid, ctrl, :more_life_than_controller, _ctx) do
    with false <- is_nil(ctrl),
         %Player{life: p_life} <- Map.get(state.players, pid),
         %Player{life: c_life} <- Map.get(state.players, ctrl) do
      p_life > c_life
    else
      _ -> false
    end
  end

  defp eval_player_cond(state, pid, ctrl, :more_cards_in_hand_than_controller, _ctx) do
    if is_nil(ctrl) do
      false
    else
      length(Zones.ids(state, {:hand, pid})) > length(Zones.ids(state, {:hand, ctrl}))
    end
  end

  defp eval_player_cond(state, pid, _ctrl, :discarded_card_this_turn, _ctx) do
    TurnHistory.cards_discarded(state.turn_history, pid) > 0
  end

  defp eval_player_cond(state, pid, _ctrl, :lost_life_this_turn, _ctx) do
    TurnHistory.life_lost(state.turn_history, pid) > 0
  end

  defp eval_player_cond(state, pid, _ctrl, :dealt_damage_this_turn, _ctx) do
    TurnHistory.damage_dealt_to_player(state.turn_history, pid) > 0
  end

  defp count_controlled_matching(state, pid, pred, ctx) do
    chars_map = Map.get(ctx, :chars_map) || Characteristics.all(state)
    norm_pred = Predicate.normalize(pred)
    base_ctx = %{controller_id: pid, source_object_id: Map.get(ctx, :source_object_id)}

    state
    |> Zones.ids(:battlefield)
    |> Enum.count(fn oid ->
      with %GameObject{} = obj <- Map.get(state.objects, oid),
           %{} = chars <- Map.get(chars_map, oid),
           true <- chars.controller_id == pid do
        Predicate.matches_object?(chars, norm_pred, Predicate.context_for_object(obj, base_ctx))
      else
        _ -> false
      end
    end)
  end

  # CR 205.2a / CR 300.1 / CR 111.6: Count distinct card types among cards (never tokens/copies)
  # in the scoped graveyard(s). When evaluated inside `Preme.Layers` (`ctx.chars_map` present),
  # never call `Characteristics.get/2` (would re-enter `Layers`); use `chars_map[oid]` if present
  # and otherwise read `CardDefinition.effective_base/3` directly.
  defp graveyard_card_types_for_eval(state, scope, ctx) do
    player_ids = graveyard_scope_players(state, scope, ctx)
    chars_map = Map.get(ctx, :chars_map)

    player_ids
    |> Enum.flat_map(fn pid -> Zones.ids(state, {:graveyard, pid}) end)
    |> Enum.reduce(MapSet.new(), fn oid, acc ->
      case Map.get(state.objects, oid) do
        %GameObject{kind: :card} = obj ->
          obj
          |> card_types_in_graveyard(state, chars_map)
          |> Enum.reduce(acc, &MapSet.put(&2, &1))

        _ ->
          acc
      end
    end)
    |> MapSet.size()
  end

  defp graveyard_scope_players(state, :all_graveyards, _ctx), do: state.turn_order

  defp graveyard_scope_players(_state, :your_graveyard, ctx) do
    case Map.get(ctx, :controller_id) do
      nil -> []
      pid -> [pid]
    end
  end

  defp graveyard_scope_players(state, :opponents_graveyards, ctx) do
    ctrl = Map.get(ctx, :controller_id)
    Enum.reject(state.turn_order, &(&1 == ctrl))
  end

  defp card_types_in_graveyard(%GameObject{object_id: oid} = obj, state, nil) do
    case Characteristics.get(state, oid) do
      {:ok, %Characteristics{types: types}} -> types
      _ -> fallback_effective_card_types(obj)
    end
  end

  defp card_types_in_graveyard(%GameObject{object_id: oid} = obj, _state, chars_map)
       when is_map(chars_map) do
    case Map.get(chars_map, oid) do
      %Characteristics{types: types} -> types
      _ -> fallback_effective_card_types(obj)
    end
  end

  defp fallback_effective_card_types(%GameObject{
         base: %CardDefinition{} = base,
         zone: zone,
         active_face: active_face
       }) do
    {eff_base, _} = CardDefinition.effective_base(base, zone, active_face)
    eff_base.types
  end

  defp fallback_effective_card_types(_obj), do: []
end
