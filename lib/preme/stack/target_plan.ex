defmodule Preme.Stack.TargetPlan do
  @moduledoc """
  CR 601.2c–d and 602.2b. Read the saved announcement without a board.
  A spell is its own source. An activated ability has a separate stack ID.
  Slots are processed in declaration order, even when an optional choice
  contributed an empty list.
  """
  def specs(%{target_specs: specs}), do: specs
  def specs(%{ability: ability}), do: Map.get(ability, :targets, [])

  def context(_pid, %{base_context: base_ctx, chosen_targets: chosen}),
    do: Map.put(base_ctx, :chosen_targets, chosen)

  def context(pid, action) do
    %{
      controller_id: pid,
      source_object_id: action[:spell_id] || action.source_oid,
      stack_object_id: action[:spell_id] || action.stack_oid,
      chosen_targets: action.chosen_targets,
      x_value: action.x_value
    }
  end

  @doc "Each earlier choice sees only the slots that preceded it. Payment has locked targets."
  def rechecks(kind, action) when kind in [:choose_targets, :divide_among_targets] do
    specs(action)
    |> Enum.take_while(&Map.has_key?(action.chosen_targets, &1.id))
    |> Enum.map_reduce(%{}, fn spec, prior ->
      refs = Map.fetch!(action.chosen_targets, spec.id)
      {{spec, refs, prior}, Map.put(prior, spec.id, refs)}
    end)
    |> elem(0)
  end

  def rechecks(_, _), do: []

  def divisions(action) do
    Enum.filter(specs(action), fn spec ->
      spec.divide != nil and Map.get(action.chosen_targets, spec.id, []) != []
    end)
  end

  @doc "One becomes-targeted observation per distinct reference, even across slots."
  def recipients(action),
    do: action.chosen_targets |> Map.values() |> List.flatten() |> Enum.uniq()
end
