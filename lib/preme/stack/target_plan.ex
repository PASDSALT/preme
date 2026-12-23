defmodule Preme.Stack.TargetPlan do
  @moduledoc """
  Pure projections over a saved spell, activated-ability, or triggered-ability
  targeting action map without inspecting board state (CR 601.2c–d, CR 602.2b,
  CR 603.3d).

  A spell is both its own source object and stack object, whereas an activated
  ability distinguishes its `source_oid` from its `stack_oid`. Target slots
  are always processed in declaration order, even when an optional slot stored
  an empty target list. Used by `Preme.Stack`, `Preme.Stack.TargetAnnouncement`,
  and `Preme.Triggers`.
  """

  @doc """
  Returns the ordered list of `%Preme.TargetSpec{}` entries for `action`
  (reading `:target_specs` for spells and triggers, or `ability.targets` for
  activated abilities).
  """
  def specs(%{target_specs: specs}), do: specs
  def specs(%{ability: ability}), do: Map.get(ability, :targets, [])

  @doc """
  Builds the targeting evaluation context map for `Preme.Targeting` from `pid`
  and `action`.

  For triggered abilities carrying `:base_context`, merges `:chosen_targets`
  into `base_context`. For spells and activated abilities, populates
  `controller_id`, `source_object_id`, `stack_object_id`, `chosen_targets`,
  and `x_value`.
  """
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

  @doc """
  Returns incremental recheck triples `{spec, refs, prior_chosen}` for each
  already-chosen leading target slot in declaration order when `kind` is a
  target-selection or target-division prompt.

  Each slot receives only the choices from slots that preceded it; traversal
  stops at the first slot whose ID is not yet present in `action.chosen_targets`
  (callers narrow `specs(action)` via `TargetAnnouncement.active_specs/2` first).
  Returns `[]` for non-targeting prompt kinds because targets are locked once
  cost payment begins.
  """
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

  @doc """
  Returns target specs in declaration order that require a division
  (`spec.divide != nil`) and received at least one chosen target on `action`
  (CR 601.2d).
  """
  def divisions(action) do
    Enum.filter(specs(action), fn spec ->
      spec.divide != nil and Map.get(action.chosen_targets, spec.id, []) != []
    end)
  end

  @doc """
  Returns all distinct target references across every slot in
  `action.chosen_targets` so "becomes the target" triggers fire at most once
  per object or player for a single spell or ability even across multiple slots
  (CR 603.2c).
  """
  def recipients(action),
    do: action.chosen_targets |> Map.values() |> List.flatten() |> Enum.uniq()
end
