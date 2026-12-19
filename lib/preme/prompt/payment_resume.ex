defmodule Preme.Prompt.PaymentResume do
  @moduledoc """
  Restores an enclosing payment prompt after a nested action (CR 605.3a, 734.1).
  Full rollback returns the saved state verbatim. Partial rollback carries
  retained activations into the outer payment before refreshing its mana pool.
  """

  alias Preme.Effects.OptionalPayment
  alias Preme.Effects.VM
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaPool
  alias Preme.PaymentConstraints
  alias Preme.Prompt
  alias Preme.Prompt.Announcement
  alias Preme.Stack
  alias Preme.Stack.ManaRollback
  alias Preme.Stack.SpellPayment
  alias Preme.Stack.UndoDiff

  def full_rollback(pre_state, cancel_ev) do
    case pre_state.pending_prompt do
      %Prompt{player_id: outer_pid} = outer ->
        {:awaiting_input, outer_pid, outer, pre_state, [cancel_ev]}

      nil ->
        {:ok, pre_state, [cancel_ev]}
    end
  end

  def partial_rollback(state, outer, kept_newest_first, cancel_ev, ctx) do
    irreversible? =
      Map.get(ctx, :non_reversible?, false) or Enum.any?(kept_newest_first, &(not &1.reversible?))

    updated = propagate_kept_mana_activations(state, outer, kept_newest_first, irreversible?)
    resume_after_action(state, updated, ctx.pre_action_state, [cancel_ev])
  end

  # CR 800.4a: a departure in any resolution prompt is independent of
  # the interrupted mana ability. Exclude it from the next undo diff.
  def after_departure(
        state,
        %Prompt{
          continuation: {mod, fun, %{on_complete: {Stack, :finish_mana_ability, fin}} = meta}
        } = prompt,
        %GameState{} = before
      ) do
    diff = UndoDiff.between(fin.before_self_state, before)
    baseline = UndoDiff.restore(%{state | pending_prompt: nil}, diff)
    updated = %{fin | before_self_state: baseline}
    saved = %{meta | on_complete: {Stack, :finish_mana_ability, updated}}
    %{prompt | continuation: {mod, fun, saved}}
  end

  def after_departure(_, prompt, _), do: prompt

  def interrupt(
        state,
        %Prompt{
          continuation: {mod, fun, %{on_complete: {Stack, :finish_mana_ability, fin}} = meta}
        } = prompt
      ) do
    interrupted = ManaRollback.interrupt(fin, state, prompt.id)
    updated = %{meta | on_complete: {Stack, :finish_mana_ability, interrupted}}
    %{prompt | continuation: {mod, fun, updated}}
  end

  def interrupt(_state, prompt), do: prompt

  def completed(state, outer, entry, fin_ctx, events) do
    new_entries = [entry | Map.get(fin_ctx, :mana_abilities_activated, [])]
    any_non_rev? = not entry.reversible? or Map.get(fin_ctx, :nested_non_reversible?, false)
    updated = propagate_kept_mana_activations(state, outer, new_entries, any_non_rev?)
    resume_after_action(state, updated, Map.get(fin_ctx, :pre_action_state), events)
  end

  # A departure during a nested choice can invalidate the enclosing
  # announcement. Only recheck once we have its actual post-activation board.
  def resume_after_action(state, prompt, before, events) do
    if before && GameState.departure_since?(state, before) do
      refresh_after_departure(%{state | pending_prompt: prompt}, prompt, before, events)
    else
      refresh(state, prompt, events)
    end
  end

  defp refresh_after_departure(
         state,
         %Prompt{continuation: {VM, fun, meta}} = prompt,
         before,
         events
       ) do
    departed =
      Enum.find(before.turn_order, &(state.players[&1].lost? and not before.players[&1].lost?))

    VM.handle_other_player_departed(state, prompt, fun, {departed, meta}, events)
  end

  defp refresh_after_departure(state, prompt, before, events) do
    if Announcement.announcement?(prompt) do
      Announcement.refresh(state, prompt, before, events)
    else
      refresh(state, prompt, events)
    end
  end

  def refresh(state, %Prompt{player_id: player_id} = outer, events) do
    resume(state, outer, player_id, events)
  end

  defp resume(state, prompt, player_id, events) do
    player = Map.fetch!(state.players, player_id)
    updated = prompt |> refresh_pool(state, player.mana_pool) |> refresh_optional(state)

    {:awaiting_input, player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  defp refresh_pool(
         %Prompt{
           player_id: pid,
           options: %{mana_of_any_type?: _} = opts,
           continuation: {Stack, :handle_pay_mana, %{spell_id: id} = ctx}
         } = prompt,
         state,
         pool
       ) do
    snapshot = Layers.evaluate_snapshot(state)
    spend = PaymentConstraints.spell_spend_context(state, pid, id, ctx.spend_context, snapshot)

    any_type? =
      PaymentConstraints.live_spell_mana_of_any_type?(
        state,
        pid,
        id,
        Map.get(ctx, :plan_mana_of_any_type?, false),
        snapshot
      )

    options =
      opts
      |> Map.merge(SpellPayment.helper_options(state, pid, id, snapshot.chars))
      |> Map.put(:mana_of_any_type?, any_type?)
      |> pool_options(pool, spend)

    updated = Map.put(ctx, :mana_of_any_type?, any_type?)
    %{prompt | options: options, continuation: {Stack, :handle_pay_mana, updated}}
  end

  defp refresh_pool(%Prompt{options: %{pool: _} = opts} = prompt, state, pool) do
    %{prompt | options: pool_options(opts, pool, extract_prompt_spend_context(prompt, state))}
  end

  defp refresh_pool(prompt, _state, _pool), do: prompt

  defp pool_options(opts, pool, spend_ctx) do
    opts = Map.put(opts, :pool, ManaPool.non_zero_map(pool))

    if Map.has_key?(opts, :usable_pool) do
      opts
      |> Map.put(:usable_pool, ManaPool.usable_mana(pool, spend_ctx))
      |> Map.put(:usable_snow_pool, ManaPool.usable_snow_by_type(pool, spend_ctx))
    else
      opts
    end
  end

  defp refresh_optional(
         %Prompt{kind: :pay_optional_cost, continuation: {_, _, %{opt_costs: costs, ctx: ctx}}} =
           prompt,
         state
       ) do
    payable = OptionalPayment.optional_non_mana_payable?(state, prompt.player_id, costs, ctx)
    %{prompt | options: Map.put(prompt.options, :non_mana_payable?, payable)}
  end

  defp refresh_optional(prompt, _state), do: prompt

  defp propagate_kept_mana_activations(
         state,
         %Prompt{
           continuation: {mod, fun, %{on_complete: {Stack, :finish_mana_ability, fin}} = meta}
         } = prompt,
         entries,
         irreversible?
       ) do
    updated = ManaRollback.resume(fin, state, entries, irreversible?)
    next = %{meta | on_complete: {Stack, :finish_mana_ability, updated}}
    %{prompt | continuation: {mod, fun, next}}
  end

  defp propagate_kept_mana_activations(
         _state,
         %Prompt{continuation: {mod, fun, ctx}} = prompt,
         kept_newest_first,
         irreversible?
       )
       when is_map(ctx) do
    updated_ctx =
      if Map.has_key?(ctx, :pay_ctx) and is_map(ctx.pay_ctx) do
        %{
          ctx
          | pay_ctx:
              merge_kept_activations_into_ctx(ctx.pay_ctx, kept_newest_first, irreversible?)
        }
      else
        merge_kept_activations_into_ctx(ctx, kept_newest_first, irreversible?)
      end

    %{prompt | continuation: {mod, fun, updated_ctx}}
  end

  defp propagate_kept_mana_activations(_state, prompt, _kept, _irreversible?), do: prompt

  defp merge_kept_activations_into_ctx(ctx, kept_newest_first, irreversible?) do
    ctx
    |> Map.update(:mana_abilities_activated, kept_newest_first, &(kept_newest_first ++ &1))
    |> Map.update(:non_reversible?, irreversible?, &(&1 or irreversible?))
  end

  defp extract_prompt_spend_context(
         %Prompt{
           player_id: pid,
           continuation: {Stack, fun, %{source_oid: src_oid}}
         },
         state
       )
       when fun in [:handle_activate_pay_mana, :handle_mana_ability_pay_mana] and
              is_integer(src_oid) do
    PaymentConstraints.ability_spend_context(state, pid, src_oid)
  end

  defp extract_prompt_spend_context(
         %Prompt{
           player_id: pid,
           continuation: {Stack, :handle_pay_mana, %{spell_id: spell_id} = ctx}
         },
         state
       )
       when is_integer(spell_id) do
    PaymentConstraints.spell_spend_context(state, pid, spell_id, Map.get(ctx, :spend_context))
  end

  defp extract_prompt_spend_context(
         %Prompt{continuation: {_m, _f, %{spend_context: sc}}},
         _state
       ),
       do: sc

  defp extract_prompt_spend_context(_prompt, _state), do: %{kind: :ability, chars: nil}
end
