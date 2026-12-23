defmodule Preme.Effects.ExecutionContext do
  @moduledoc """
  Shared execution-context and environment helpers for `Preme.Effects.VM` and sibling
  `Preme.Effects.*` modules.

  Maintains `:let` batch capture recording, public zone-move identity tracking (CR 400.7j),
  effect non-reversibility flags (CR 730.1), predicate evaluation contexts, and live-player
  checks.
  """
  alias Preme.Effects.Bindings
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Player
  alias Preme.Predicate

  @doc """
  Records `batch_events` into any active `:let` capture stack in `env` and tracks public-zone
  object ID transitions in `:"$moved_objects"` (CR 400.7j).
  """
  def record_batch_events(env, batch_events) when is_list(batch_events) do
    env
    |> Bindings.record(batch_events)
    |> record_public_zone_moves(batch_events)
  end

  @doc """
  Updates `{ctx, env}` after an `EventPipeline` batch completes.

  Records `batch_events` in `env` via `record_batch_events/2` and sets
  `ctx[:effect_non_reversible?]` to `true` if either `caller_events` or `batch_events`
  contains a non-reversible event (CR 730.1).
  """
  def after_batch(ctx, env, caller_events, batch_events) do
    env = record_batch_events(env, batch_events)
    {mark_ctx_non_reversible_if_needed(ctx, caller_events, batch_events), env}
  end

  defp mark_ctx_non_reversible_if_needed(ctx, caller_events, batch_events) do
    if Map.get(ctx, :effect_non_reversible?, false) or Events.non_reversible?(batch_events) or
         Events.non_reversible?(caller_events) do
      Map.put(ctx, :effect_non_reversible?, true)
    else
      ctx
    end
  end

  # CR 400.7j: Record public-zone object identity transitions caused by this effect
  # so subsequent instructions in the same effect can find the new object.
  defp record_public_zone_moves(env, []), do: env

  defp record_public_zone_moves(env, batch_events) when is_list(batch_events) do
    updates =
      Enum.reduce(batch_events, %{}, fn
        %Events.MoveZone{object_id: old_oid, new_object_id: new_oid, to: to}, acc
        when is_integer(old_oid) and is_integer(new_oid) and new_oid != old_oid ->
          if public_zone_dest?(to), do: Map.put(acc, old_oid, new_oid), else: acc

        _, acc ->
          acc
      end)

    if map_size(updates) == 0 do
      env
    else
      existing = Map.get(env, :"$moved_objects", %{})
      Map.put(env, :"$moved_objects", Map.merge(existing, updates))
    end
  end

  defp public_zone_dest?(:battlefield), do: true
  defp public_zone_dest?(:stack), do: true
  defp public_zone_dest?(:exile), do: true
  defp public_zone_dest?({:graveyard, _}), do: true
  defp public_zone_dest?(_), do: false

  @doc """
  Resolves the source object's `entity_id` from `ctx[:source_entity_id]`, live
  `state.objects`, or `state.lki`, returning `nil` if unavailable.
  """
  def resolve_source_entity_id(state, src_oid, ctx) do
    Map.get(ctx, :source_entity_id) ||
      case src_oid && Map.get(state.objects, src_oid) do
        %GameObject{entity_id: eid} ->
          eid

        _ ->
          case src_oid && Map.get(state.lki, src_oid) do
            %{entity_id: eid} -> eid
            _ -> nil
          end
      end
  end

  @doc """
  Builds the base predicate evaluation context map for checking object predicates during
  effect execution (`controller_id`, source identity, triggering player, `x_value`, `targets`,
  and effective `choices`).
  """
  def predicate_base_ctx(state, pid, ctx) do
    src_oid = Map.get(ctx, :source_object_id)

    %{
      controller_id: pid,
      source_object_id: src_oid,
      source_entity_id: resolve_source_entity_id(state, src_oid, ctx),
      triggering_player_id: Eval.eval_triggering_player_id(state, ctx),
      x_value: Map.get(ctx, :x_value),
      targets: Map.get(ctx, :targets, %{}),
      choices: effective_vm_choices(state, src_oid, ctx)
    }
  end

  @doc """
  Extends `base_ctx` with battlefield-specific predicate fields (`in_combat?`, `attacking?`,
  and `attached_to_source?`) for `obj`.
  """
  def battlefield_pred_ctx(state, %GameObject{object_id: oid} = obj, base_ctx, ctx) do
    host = source_attached_host_oid(state, Map.get(base_ctx, :source_object_id), ctx)

    Predicate.context_for_object(
      obj,
      Map.merge(base_ctx, %{
        in_combat?:
          Preme.CombatState.attacking?(state.combat, oid) or
            Preme.CombatState.blocking?(state.combat, oid),
        attacking?: Preme.CombatState.attacking?(state.combat, oid),
        attached_to_source?: not is_nil(host) and oid == host
      })
    )
  end

  defp source_attached_host_oid(state, src_oid, ctx) when is_integer(src_oid) do
    case Map.get(state.objects, src_oid) do
      %GameObject{zone: :battlefield, attached_to: host_oid} ->
        host_oid

      _ ->
        case Map.get(state.lki, src_oid) || Map.get(ctx, :source_lki) do
          %{attached_to: oid} when is_integer(oid) -> oid
          _ -> nil
        end
    end
  end

  defp source_attached_host_oid(_state, _src_oid, _ctx), do: nil

  @doc """
  Merges saved choices on the source object (or its last-known snapshot) with overrides in
  `ctx[:choices]`.
  """
  def effective_vm_choices(state, src_oid, ctx) do
    src_choices =
      case (is_integer(src_oid) &&
              (Map.get(state.objects, src_oid) || Map.get(state.lki, src_oid))) ||
             Map.get(ctx, :source_lki) do
        %{choices: c} when is_map(c) -> c
        _ -> %{}
      end

    Map.merge(src_choices, Map.get(ctx, :choices) || %{})
  end

  @doc """
  Returns `true` when `pid` is still a live player in `state`.
  """
  def live_player?(state, pid) do
    Player.live?(state.players, pid)
  end
end
