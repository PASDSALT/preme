defmodule Preme.Effects.ExecutionContext do
  @moduledoc false
  alias Preme.Events
  alias Preme.GameObject
  alias Preme.IR.Eval
  alias Preme.Player
  alias Preme.Predicate

  @doc false
  def record_batch_events(env, batch_events) when is_list(batch_events) do
    env
    |> record_let_events(batch_events)
    |> record_public_zone_moves(batch_events)
  end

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

  defp record_let_events(env, []), do: env

  defp record_let_events(env, batch_events) when is_list(batch_events) do
    case Map.get(env, :"$let_stack") do
      [top | tail] -> Map.put(env, :"$let_stack", [top ++ batch_events | tail])
      _ -> env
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

  @doc false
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

  def live_player?(state, pid) do
    match?(%Player{lost?: false}, Map.get(state.players, pid))
  end
end
