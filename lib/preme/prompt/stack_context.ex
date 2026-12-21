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
end
