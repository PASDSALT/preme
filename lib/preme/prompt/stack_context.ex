defmodule Preme.Prompt.StackContext do
  @moduledoc """
  Read-only view of a stack announcement. Keep the callback and serialized
  context unchanged across cancellation, concession and nested mana prompts.
  """
  alias Preme.{GameState, Prompt}

  @cancellable_direct_funs [
    :handle_choose_cast_plan,
    :handle_choose_kicker,
    :handle_choose_buyback,
    :handle_activate_pay_mana,
    :handle_mana_ability_pay_mana
  ]

  @cancellable_cast_ctx_funs [
    :handle_cast_choose_modes,
    :handle_choose_additional_cost,
    :handle_choose_squad,
    :handle_cast_choose_x,
    :handle_cast_choose_hybrid,
    :handle_cast_choose_targets,
    :handle_cast_divide_among_targets,
    :handle_pay_mana,
    :handle_pay_remove_counters,
    :handle_pay_cost_objects
  ]

  @cancellable_act_ctx_funs [
    :handle_activate_choose_modes,
    :handle_activate_choose_x,
    :handle_activate_choose_hybrid,
    :handle_activate_choose_targets,
    :handle_activate_divide_among_targets
  ]

  @cancellable_mana_ctx_funs [
    :handle_mana_ability_choose_x,
    :handle_mana_ability_choose_hybrid
  ]

  @cancellable_pay_ctx_funs [
    :handle_activate_pay_cost_objects,
    :handle_mana_ability_pay_cost_objects
  ]

  @locations [
    direct: @cancellable_direct_funs,
    cast_ctx: @cancellable_cast_ctx_funs,
    act_ctx: @cancellable_act_ctx_funs,
    mana_ctx: @cancellable_mana_ctx_funs,
    pay_ctx: @cancellable_pay_ctx_funs
  ]
  @by_function for {key, funs} <- @locations, fun <- funs, into: %{}, do: {fun, key}
  @nested Keyword.keys(@locations) -- [:direct]

  # Reserve a serial at activation start so an interrupted parent and all
  # its children have distinct identities. Only continuations carry the
  # high-water mark. In particular it survives a nested snapshot restore.
  def next_activation_id(%Prompt{continuation: {_, _, %{activation_serial: n}}}), do: n + 1
  def next_activation_id(_), do: 1

  def carry_serial(
        {:awaiting_input, pid, %Prompt{continuation: {m, f, ctx}} = p, state, events},
        n
      )
      when n > 0 and is_map(ctx) do
    # Cancelling the reserved activation before it completed (and before
    # any child completed) restores the exact outer prompt.
    unused =
      n == next_activation_id(p) and
        Enum.any?(
          events,
          &match?(%Preme.Events.ActionCancelled{action: {:mana_ability, _, _}}, &1)
        )

    if unused or n < next_activation_id(p) do
      {:awaiting_input, pid, p, state, events}
    else
      updated = %{p | continuation: {m, f, Map.put(ctx, :activation_serial, n)}}
      {:awaiting_input, pid, updated, %{state | pending_prompt: updated}, events}
    end
  end

  def carry_serial(result, _), do: result

  def cancellable?(fun, ctx) when is_map(ctx) do
    action =
      case Map.fetch(@by_function, fun) do
        {:ok, :direct} -> ctx
        {:ok, key} -> Map.get(ctx, key)
        :error -> nil
      end

    match?(%{pre_action_state: %GameState{}}, action)
  end

  def cancellable?(_, _), do: false

  def action(ctx), do: nested(ctx) || Map.get(ctx, :action_ctx) || ctx

  defp nested(ctx), do: Enum.find_value(@nested, &Map.get(ctx, &1))

  def frozen_tops(ctx) do
    action = action(ctx)

    case ctx[:pre_action_state] || action[:pre_action_state] || ctx[:pre_cast_state] ||
           action[:pre_cast_state] do
      %GameState{} = before -> before.frozen_library_tops
      _ -> %{}
    end
  end

  def locks(%{locked_abilities: locks}), do: locks
  def locks(ctx) when is_map(ctx), do: locks(nested(ctx) || Map.get(ctx, :ctx))
  def locks(_), do: MapSet.new()

  def interrupted(%{mode: {:prompt, %Prompt{} = outer}}), do: {:outer_prompt, outer}
  def interrupted(%{on_complete: {_, _, _} = callback}), do: {:on_complete, callback}
  def interrupted(ctx) when is_map(ctx), do: interrupted(nested(ctx))
  def interrupted(_), do: :none

  @enclosing_prompt_keys [
    :mode,
    :on_complete,
    :k,
    :on_illegal_filtered_discard,
    :cast_ctx,
    :act_ctx,
    :mana_ctx,
    :pay_ctx,
    :action_ctx,
    :ctx
  ]

  @doc """
  Returns true when `prompt` is itself cancellable or wraps a live cancellable
  enclosing prompt (such as a non-cancellable VM/replacement prompt raised
  during an outer announcement).
  """
  def announcement_open?(%Prompt{continuation: {_mod, _fun, ctx}} = prompt) do
    Prompt.cancellable?(prompt) or has_cancellable_enclosing?(ctx)
  end

  def announcement_open?(_), do: false

  defp has_cancellable_enclosing?(%Prompt{} = prompt), do: announcement_open?(prompt)
  defp has_cancellable_enclosing?({:prompt, %Prompt{} = prompt}), do: announcement_open?(prompt)

  defp has_cancellable_enclosing?({_m, _f, next_ctx}) when is_map(next_ctx),
    do: has_cancellable_enclosing?(next_ctx)

  defp has_cancellable_enclosing?(%{} = map) when not is_struct(map) do
    Enum.any?(@enclosing_prompt_keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, val} -> has_cancellable_enclosing?(val)
        :error -> false
      end
    end)
  end

  defp has_cancellable_enclosing?(_), do: false

  @doc """
  Identifies the announcement represented by a prompt or continuation context so
  an enclosing cancellation after commit can be distinguished from cancelling this action.
  """
  def action_id(%Prompt{kind: :pay_optional_cost}), do: :none

  def action_id(%Prompt{continuation: {_mod, :handle_choose_play_permission, %{entity_id: eid}}}),
    do: {:play_permission, eid}

  def action_id(%Prompt{
        continuation:
          {_mod, :handle_choose_mana,
           %{on_complete: {_m, :finish_mana_ability, %{object_id: oid, ability_id: ab_id}}}}
      }),
      do: {:mana_ability, oid, ab_id}

  def action_id(%Prompt{
        continuation: {_mod, :handle_choose_mana, %{ctx: %{source_entity_id: eid}}}
      }),
      do: {:choose_mana, eid}

  def action_id(%Prompt{continuation: {_mod, _fun, ctx}}) when is_map(ctx),
    do: action_id(ctx)

  def action_id(%{} = ctx) do
    act = action(ctx)

    cond do
      is_integer(act[:spell_id]) ->
        {:spell, act.spell_id}

      is_integer(act[:stack_oid]) ->
        {:ability, act.stack_oid}

      is_integer(act[:source_oid]) and is_map(act[:ability]) and
          Map.has_key?(act.ability, :id) ->
        {:mana_ability, act.source_oid, act.ability.id}

      is_integer(act[:source_oid]) and Map.has_key?(act, :ability_id) ->
        {:mana_ability, act.source_oid, act.ability_id}

      Map.has_key?(ctx, :action_ctx) or
          act[:kind] in [:turn_face_up, :foretell, :plot, :suspend] ->
        case ctx[:entity_id] || act[:entity_id] do
          eid when not is_nil(eid) -> {:special, eid}
          _ -> nil
        end

      match?(
        {_mod, :finish_mana_ability, %{object_id: oid, ability_id: _}} when is_integer(oid),
        ctx[:on_complete]
      ) ->
        {_mod, :finish_mana_ability, %{object_id: oid, ability_id: ab_id}} = ctx.on_complete
        {:mana_ability, oid, ab_id}

      true ->
        nil
    end
  end

  def action_id(_), do: nil
end
