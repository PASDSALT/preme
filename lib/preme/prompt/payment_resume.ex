defmodule Preme.Prompt.PaymentResume do
  @moduledoc """
  Restores and refreshes an enclosing payment or mana-ability prompt after a nested
  action completes, rolls back, or spans a player departure (CR 605.3a, CR 734.1,
  CR 800.4a).

  Used by `Preme.Stack`, `Preme.Stack.Cancellation`, `Preme.Prompt.Announcement`,
  `Preme.SpecialActions`, `Preme.Engine`, and `Preme.Effects.VM`:

    * Full rollback (`full_rollback/2`) returns the saved pre-action state verbatim.
    * Partial rollback (`partial_rollback/5`) and normal completion (`completed/5`) carry
      retained mana activations and irreversibility flags into the outer prompt's
      continuation, reconcile any intervening player departure, and recompute live
      mana-pool and helper options via `refresh/3`.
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

  @doc """
  CR 734.1: Returns `pre_state` untouched after a full rollback.

  Emits `{:awaiting_input, outer_pid, outer, pre_state, [cancel_ev]}` when `pre_state`
  already had a pending prompt, or `{:ok, pre_state, [cancel_ev]}` when returning to
  priority.
  """
  def full_rollback(pre_state, cancel_ev) do
    case pre_state.pending_prompt do
      %Prompt{player_id: outer_pid} = outer ->
        {:awaiting_input, outer_pid, outer, pre_state, [cancel_ev]}

      nil ->
        {:ok, pre_state, [cancel_ev]}
    end
  end

  @doc """
  CR 734.1: Resumes `outer` on `state` after a partial rollback.

  Propagates retained mana activations (`kept_newest_first`) and irreversibility into
  `outer`'s continuation, then handles any intervening player departure or refreshes live
  payment options.
  """
  def partial_rollback(state, outer, kept_newest_first, cancel_ev, ctx) do
    irreversible? =
      Map.get(ctx, :non_reversible?, false) or Enum.any?(kept_newest_first, &(not &1.reversible?))

    updated = propagate_kept_mana_activations(state, outer, kept_newest_first, irreversible?)
    resume_after_action(state, updated, ctx.pre_action_state, [cancel_ev])
  end

  @doc """
  CR 800.4a: Rebases an interrupted mana ability's `before_self_state` after another
  player departs while a resolution prompt is open.

  Excludes the unrelated departure from the saved rollback baseline via
  `Preme.Stack.UndoDiff` so cancelling the mana ability later does not undo the departure.
  Returns `prompt` unchanged when it is not a `finish_mana_ability` continuation or
  `before` is not a `%Preme.GameState{}`.
  """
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

  @doc """
  Marks an interrupted mana ability's `finish_mana_ability` continuation via
  `Preme.Stack.ManaRollback.interrupt/3` when a nested action interrupts it, separating
  the parent's own pre-choice state from subsequent nested activations.

  Returns `prompt` unchanged for all other prompts.
  """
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

  @doc """
  Resumes `outer` after a nested mana ability completes normally (CR 605.3a).

  Prepends the completed rollback `entry`, propagates any irreversibility from `fin_ctx`,
  and delegates to `resume_after_action/4`.
  """
  def completed(state, outer, entry, fin_ctx, events) do
    new_entries = [entry | Map.get(fin_ctx, :mana_abilities_activated, [])]
    any_non_rev? = not entry.reversible? or Map.get(fin_ctx, :nested_non_reversible?, false)
    updated = propagate_kept_mana_activations(state, outer, new_entries, any_non_rev?)
    resume_after_action(state, updated, Map.get(fin_ctx, :pre_action_state), events)
  end

  @doc """
  Resumes `prompt` on `state` after a nested action finishes or partially rolls back.

  If any player departed between `before` and `state`, routes through departure recovery
  (`Preme.Effects.VM.handle_other_player_departed/5` or
  `Preme.Prompt.Announcement.refresh/4`); otherwise refreshes live payment options via
  `refresh/3`.
  """
  # A departure during a nested choice can invalidate the enclosing announcement.
  # Recheck only once the post-activation board is established.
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

  @doc """
  Recomputes live payment options on `outer` (`:pool`, `:usable_pool`,
  `:usable_snow_pool`, spell payment helpers, `mana_of_any_type?`, and
  `:non_mana_payable?` for `:pay_optional_cost`), installs the updated prompt on `state`
  with `priority_player_id: nil`, and returns
  `{:awaiting_input, player_id, updated_prompt, next_state, events}`.
  """
  def refresh(state, %Prompt{player_id: player_id} = outer, events) do
    resume(state, outer, player_id, events)
  end

  defp resume(state, prompt, player_id, events) do
    player = Map.fetch!(state.players, player_id)
    updated = prompt |> refresh_pool(state, player.mana_pool) |> refresh_optional(state)

    {:awaiting_input, player_id, updated,
     %{state | priority_player_id: nil, pending_prompt: updated}, events}
  end

  # Spell `:pay_mana` prompts also depend on live continuous effects for
  # `mana_of_any_type?` and convoke/improvise/delve helper availability.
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

  # Attach retained activations to either an interrupted mana ability's rollback
  # frame (`finish_mana_ability`) or a payment prompt's continuation context.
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
