defmodule Preme.Prompt.ActionFacts do
  @moduledoc """
  Read-only facts used when exploring an action before committing it.
  Stack owns the saved contexts. The explorer receives only the inputs
  needed to bound X, inspect targets and decide whether probes can be reused.
  """

  alias Preme.Prompt
  alias Preme.Stack
  alias Preme.Stack.CastCost

  @doc """
  CR 605.3c: the mana abilities, as `{object_id, ability_id}`, that are still being
  activated while `prompt` is pending. A cost being paid keeps them in Stack's own
  context; an effect that pauses as it resolves keeps them in its execution context.
  """
  @spec locked_abilities(Prompt.t() | nil) :: MapSet.t()
  def locked_abilities(%Prompt{continuation: {_, _, ctx}}), do: context_locks(ctx)
  def locked_abilities(_), do: MapSet.new()

  defp context_locks(%{locked_abilities: locks}), do: locks
  defp context_locks(%{cast_ctx: cast}), do: context_locks(cast)
  defp context_locks(%{mana_ctx: mana}), do: context_locks(mana)
  defp context_locks(%{pay_ctx: pay}), do: context_locks(pay)
  defp context_locks(%{ctx: inner}), do: context_locks(inner)
  defp context_locks(_), do: MapSet.new()

  def unlocked?(prompt), do: MapSet.size(locked_abilities(prompt)) == 0

  def spell_x?(%Prompt{continuation: {Stack, :handle_cast_choose_x, _}}), do: true
  def spell_x?(_), do: false

  def spell_base_cost(%Prompt{continuation: {Stack, :handle_cast_choose_x, %{cast_ctx: cast}}}),
    do: {:ok, cast.base_cost}

  def spell_base_cost(_), do: :none

  def x_targets(%Prompt{continuation: {Stack, :handle_cast_choose_x, ctx}}),
    do: get_in(ctx, [:cast_ctx, :target_specs]) || []

  def x_targets(%Prompt{
        continuation: {Stack, :handle_activate_choose_x, %{target_specs: specs}}
      }),
      do: specs

  def x_targets(_), do: []

  def x_payment(%Prompt{
        continuation: {Stack, :handle_cast_choose_x, %{cast_ctx: cast, max: max}}
      }) do
    {:spell,
     %{
       spell_id: cast.spell_id,
       base_cost: cast.base_cost,
       base_cost_reduction: Map.get(cast, :base_cost_reduction, %{}),
       self_reductions: cast.self_reductions,
       non_mana_costs: cast.non_mana_costs,
       mana_of_any_type?: Map.get(cast, :mana_of_any_type?, false),
       additional_mana: CastCost.raw_additional_mana(cast)
     }, max}
  end

  def x_payment(%Prompt{
        continuation: {Stack, :handle_activate_choose_x, %{act_ctx: act}},
        options: opts
      }) do
    costs = Map.get(Map.get(act, :ability, %{}), :cost, [])

    mana =
      Map.get(act, :mana_cost) ||
        Enum.find_value(costs, %{}, fn
          {:mana, mc} -> mc
          _ -> nil
        end)

    {:ability, Map.get(act, :source_oid), mana, Map.get(opts, :max)}
  end

  def x_payment(_), do: :unknown

  def target_reductions(%Prompt{
        continuation: {Stack, :handle_cast_choose_targets, %{cast_ctx: %{self_reductions: reds}}}
      })
      when is_list(reds) do
    Enum.flat_map(reds, fn
      %{condition: {:targets_match, pred}} -> [pred]
      _ -> []
    end)
  end

  def target_reductions(_), do: []

  def dynamic_x_cost?(prompt) do
    case x_payment(prompt) do
      {:spell, facts, _} -> Enum.any?(facts.self_reductions, &references_x?/1)
      _ -> false
    end
  end

  def x_filter?(%{filter: filter}), do: references_x?(filter)

  defp references_x?(:x), do: true
  defp references_x?(term) when is_tuple(term), do: references_x?(Tuple.to_list(term))
  defp references_x?(term) when is_list(term), do: Enum.any?(term, &references_x?/1)
  defp references_x?(term) when is_map(term), do: references_x?(Map.values(term))
  defp references_x?(_), do: false

  # Modes compose targets and effects. They do not change a fixed mana
  # demand. Only apply this scope to a proven mana shortage.
  def shortage_scope(
        %Prompt{continuation: {Stack, :handle_pay_mana, %{cast_ctx: cast}}},
        snapshot
      ) do
    if not reads_targets?(cast.self_reductions) and
         not Enum.any?(snapshot.rules.cost_modifiers, &reads_targets?(&1[:filter])),
       do: :targets,
       else: :branch
  end

  # Activation payment uses the announced ability cost and any cycling
  # reduction. Neither depends on the chosen targets or the division.
  def shortage_scope(%Prompt{continuation: {Stack, :handle_activate_pay_mana, _}}, _),
    do: :targets

  def shortage_scope(_, _), do: :branch

  # Cost modifiers receive the selected targets through the predicate context.
  defp reads_targets?({op, _})
       when op in [:targets_match, :targets_object, :slot, :not_in_slot, :attached_to_slot],
       do: true

  defp reads_targets?(term) when is_tuple(term), do: reads_targets?(Tuple.to_list(term))
  defp reads_targets?(terms) when is_list(terms), do: Enum.any?(terms, &reads_targets?/1)
  defp reads_targets?(term) when is_map(term), do: reads_targets?(Map.values(term))
  defp reads_targets?(_), do: false
end
