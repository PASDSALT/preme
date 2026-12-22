defmodule Preme.Stack.Cancellation do
  @moduledoc """
  CR 734.1. Reverse mana once and report one cancellation per action.
  On full rollback the saved state already contains the original question.
  On partial rollback undo the announcement on the live board without
  emitting zone-change events. Nested payments resume without priority.
  """
  alias Preme.{Events, GameObject, GameState, Prompt, Turn}
  alias Preme.Prompt.{PaymentResume, StackContext}
  alias Preme.Stack.{ManaRollback, UndoDiff}

  def cast(state, player_id, cast_ctx, opts \\ []) do
    cancel_ctx = %{
      keep_mana: Map.get(cast_ctx, :keep_mana, []),
      non_reversible?:
        Keyword.get(opts, :non_reversible?, Map.get(cast_ctx, :non_reversible?, false)),
      mana_abilities_activated:
        Keyword.get(
          opts,
          :mana_abilities_activated,
          Map.get(cast_ctx, :mana_abilities_activated, [])
        )
    }

    before = cast_ctx.pre_action_state

    case reverse(
           state,
           before,
           player_id,
           cast_ctx.entity_id,
           {:spell, cast_ctx.spell_id},
           cancel_ctx
         ) do
      {:full_rollback, restored, event, _} ->
        PaymentResume.full_rollback(restored, event)

      {:partial_rollback, restored, event, kept} ->
        restore_cast(restored, before, cast_ctx, event, kept, cancel_ctx)
    end
  end

  def activation(state, pid, ctx) do
    case reverse(
           state,
           ctx.pre_action_state,
           pid,
           ctx.source_entity_id,
           {:ability, ctx.stack_oid},
           ctx
         ) do
      {:full_rollback, restored, event, _} ->
        {:ok, restored, [event]}

      {:partial_rollback, restored, event, _} ->
        priority(undo_remove_stack_ability(restored, ctx.stack_oid), event)
    end
  end

  def special(state, before, pid, eid, ctx) do
    case reverse(state, before, pid, eid, {:special, eid}, ctx) do
      {:full_rollback, restored, event, _} -> {:ok, restored, [event]}
      {:partial_rollback, restored, event, _} -> priority(restored, event)
    end
  end

  def mana(state, pid, ctx) do
    case reverse(
           state,
           ctx.pre_action_state,
           pid,
           ctx.source_entity_id,
           StackContext.action_id(ctx),
           ctx
         ) do
      {:full_rollback, restored, event, _} ->
        PaymentResume.full_rollback(restored, event)

      {:partial_rollback, restored, event, kept} ->
        case ctx.mode do
          :priority -> priority(restored, event)
          {:prompt, outer} -> PaymentResume.partial_rollback(restored, outer, kept, event, ctx)
        end
    end
  end

  def cancel_mana_choice(player_id, meta, fin_ctx) do
    # CR 734.1: the interrupted ability's own costs must always be undone.
    # The optional reversals concern only the completed activations inside it.
    {before_costs, nested} = ManaRollback.before_choice(fin_ctx)

    mana(before_costs || meta.pre_action_state, player_id, %{
      pre_action_state: meta.pre_action_state,
      source_oid: fin_ctx.object_id,
      ability_id: fin_ctx.ability_id,
      source_entity_id: fin_ctx.entity_id,
      mode: fin_ctx.mode,
      keep_mana: Map.get(meta, :keep_mana, []),
      mana_abilities_activated: nested
    })
  end

  defp reverse(state, before, pid, eid, action, ctx) do
    {rollback, restored, reversed, kept} = ManaRollback.reverse(state, before, ctx)

    event = %Events.ActionCancelled{
      player_id: pid,
      reason: :cancelled,
      entity_id: eid,
      action: action,
      reversed_mana_abilities: reversed
    }

    {rollback, restored, event, kept}
  end

  defp restore_cast(state, before, cast, event, kept, cancel_ctx) do
    restored =
      state
      |> UndoDiff.restore_spell(before, cast.spell_id, Map.get(cast, :origin_object_id))
      |> restore_claimed_next_spell_effects(before, cast.spell_id)

    case before.pending_prompt do
      %Prompt{} = outer ->
        interrupted_outer = PaymentResume.interrupt(before, outer)

        PaymentResume.partial_rollback(
          restored,
          interrupted_outer,
          kept,
          event,
          Map.put(cancel_ctx, :pre_action_state, before)
        )

      nil ->
        priority(restored, event)
    end
  end

  defp priority(state, event) do
    next = %{state | pending_prompt: nil, priority_player_id: nil}
    Turn.grant_priority_with_sba(next, event.player_id, [event])
  end

  defp undo_remove_stack_ability(%GameState{} = state, stack_oid) do
    case Map.fetch(state.objects, stack_oid) do
      {:ok, %GameObject{zone: :stack}} ->
        zones = Map.update!(state.zones, :stack, &List.delete(&1, stack_oid))
        objects = Map.delete(state.objects, stack_oid)
        %{state | zones: zones, objects: objects}

      _ ->
        state
    end
  end

  defp restore_claimed_next_spell_effects(restored_state, pre_state, spell_id) do
    unclaimed_pre =
      for eff <- pre_state.continuous_effects,
          not is_nil(eff.unclaimed_next_spell_filter),
          into: %{} do
        {eff.id, eff}
      end

    if map_size(unclaimed_pre) == 0 do
      restored_state
    else
      target_set = MapSet.new([spell_id])

      updated =
        Enum.map(
          restored_state.continuous_effects,
          &maybe_unclaim_next_spell_effect(&1, unclaimed_pre, target_set)
        )

      %{restored_state | continuous_effects: updated}
    end
  end

  defp maybe_unclaim_next_spell_effect(eff, unclaimed_pre, target_set) do
    case Map.get(unclaimed_pre, eff.id) do
      %{unclaimed_next_spell_filter: f, affected_object_ids: a}
      when is_nil(eff.unclaimed_next_spell_filter) ->
        if eff.affected_object_ids == target_set do
          %{eff | unclaimed_next_spell_filter: f, affected_object_ids: a}
        else
          eff
        end

      _ ->
        eff
    end
  end
end
