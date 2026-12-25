defmodule Preme.Prompt.ActionFacts do
  @moduledoc """
  Read-only queries over pending prompt continuations for action exploration and planning.

  `Preme.Stack` owns the serialized continuation schemas; `Preme.LegalActions`,
  `Preme.PaymentPlanner`, `Preme.Prompt.PaymentSpec`, and `Preme.Stack` read through this
  module to inspect CR 605.3c mana-ability locks, bound X choices, detect target-dependent
  cost reductions, and scope proven mana-shortage pruning without coupling to raw
  continuation maps.
  """

  alias Preme.Prompt
  alias Preme.Stack
  alias Preme.Stack.CastCost

  @doc """
  CR 605.3c: Returns the `MapSet` of `{object_id, ability_id}` mana abilities currently
  mid-activation while `prompt` is pending.

  A cost being paid keeps locks in its stack context; an effect paused during resolution
  keeps them in its execution context. Returns an empty `MapSet` when `prompt` is `nil`
  or carries no locks.
  """
  @spec locked_abilities(Prompt.t() | nil) :: MapSet.t()
  def locked_abilities(%Prompt{continuation: {_, _, ctx}}),
    do: Preme.Prompt.StackContext.locks(ctx)

  def locked_abilities(_), do: MapSet.new()

  @doc "Returns `true` when no CR 605.3c mana-ability locks are active on `prompt`."
  def unlocked?(prompt), do: MapSet.size(locked_abilities(prompt)) == 0

  @doc "Returns `true` when `prompt` is a spell `:choose_x` announcement."
  def spell_x?(%Prompt{continuation: {Stack, :handle_cast_choose_x, _}}), do: true
  def spell_x?(_), do: false

  @doc "Returns `{:ok, base_cost}` for a spell `:choose_x` prompt, or `:none` otherwise."
  def spell_base_cost(%Prompt{continuation: {Stack, :handle_cast_choose_x, %{cast_ctx: cast}}}),
    do: {:ok, cast.base_cost}

  def spell_base_cost(_), do: :none

  @doc """
  Returns the `%Preme.TargetSpec{}` list attached to a spell or activated-ability
  `:choose_x` prompt, or `[]` for other prompts.
  """
  def x_targets(%Prompt{continuation: {Stack, :handle_cast_choose_x, ctx}}),
    do: get_in(ctx, [:cast_ctx, :target_specs]) || []

  def x_targets(%Prompt{
        continuation: {Stack, :handle_activate_choose_x, %{target_specs: specs}}
      }),
      do: specs

  def x_targets(_), do: []

  @doc """
  Extracts cost and upper-bound facts for a spell or activated-ability `:choose_x` prompt.

  Returns `{:spell, facts, max}` for spell casts, `{:ability, source_oid, mana_cost, max}`
  for activated abilities, or `:unknown` for other prompts (including mana abilities and
  special actions).
  """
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

  @doc """
  Extracts cost and upper-bound facts for a supported `:choose_x` or
  `:choose_squad` prompt continuation, or returns `:unknown` for unsupported
  prompt continuations.

  Covers spell casts (`:spell_x`, `:spell_squad`), non-mana activated abilities
  (`:activated_ability_x`), mana abilities (`:mana_ability_x`), and special
  actions (`:special_action_x` for `:suspend` and `:turn_face_up`).
  """
  def choice_payment(%Prompt{
        continuation: {Stack, :handle_cast_choose_x, %{cast_ctx: cast, max: max}}
      }) do
    {:spell_x,
     %{
       spell_id: cast.spell_id,
       base_cost: cast.base_cost || %{},
       base_cost_reduction: Map.get(cast, :base_cost_reduction, %{}),
       self_reductions: cast.self_reductions || [],
       additional_mana:
         if(Map.get(cast, :hybrid_includes_additional?, false),
           do: %{},
           else: CastCost.raw_additional_mana(cast)
         )
     }, max}
  end

  def choice_payment(%Prompt{
        continuation:
          {Stack, :handle_choose_squad, %{cast_ctx: cast, choice: %{squad_cost: squad_cost}}},
        options: opts
      }) do
    {:spell_squad,
     %{
       spell_id: cast.spell_id,
       base_cost: cast.base_cost || %{},
       base_cost_reduction: Map.get(cast, :base_cost_reduction, %{}),
       self_reductions: cast.self_reductions || [],
       additional_mana:
         if(Map.get(cast, :hybrid_includes_additional?, false),
           do: %{},
           else: CastCost.raw_additional_mana(cast)
         ),
       squad_cost: squad_cost || %{}
     }, Map.get(opts || %{}, :max)}
  end

  def choice_payment(%Prompt{
        continuation: {Stack, :handle_activate_choose_x, %{act_ctx: act}},
        options: opts
      }) do
    ability = Map.get(act, :ability, %{})

    {:activated_ability_x,
     %{
       source_oid: Map.get(act, :source_oid),
       mana_cost: ability_mana_cost(act, ability),
       cycling?: Map.get(ability, :cycling?, false),
       ninjutsu?: Map.get(ability, :ninjutsu?, false)
     }, Map.get(opts || %{}, :max)}
  end

  def choice_payment(%Prompt{
        continuation: {Stack, :handle_mana_ability_choose_x, %{mana_ctx: mana}},
        options: opts
      }) do
    ability = Map.get(mana, :ability, %{})

    {:mana_ability_x,
     %{
       source_oid: Map.get(mana, :source_oid),
       mana_cost: ability_mana_cost(mana, ability)
     }, Map.get(opts || %{}, :max)}
  end

  def choice_payment(%Prompt{
        continuation: {Preme.SpecialActions, :handle_choose_x, %{kind: kind, raw_cost: raw_cost}},
        options: opts
      })
      when kind in [:suspend, :turn_face_up] do
    {:special_action_x,
     %{
       kind: kind,
       mana_cost: raw_cost || %{}
     }, Map.get(opts || %{}, :max)}
  end

  def choice_payment(_), do: :unknown

  defp ability_mana_cost(ctx, ability) do
    costs = Map.get(ability, :cost, [])

    Map.get(ctx, :mana_cost) ||
      Enum.find_value(costs, %{}, fn
        {:mana, mc} -> mc
        _ -> nil
      end)
  end

  @doc """
  Returns predicates from `{:targets_match, pred}` self-cost-reductions on a spell
  `:choose_targets` prompt, or `[]` for other prompts.
  """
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

  @doc """
  Returns `true` when a spell `:choose_x` prompt has a self-cost-reduction referencing `:x`,
  meaning mana cost need not be monotonic in X.
  """
  def dynamic_x_cost?(prompt) do
    case x_payment(prompt) do
      {:spell, facts, _} -> Enum.any?(facts.self_reductions, &references_x?/1)
      _ -> false
    end
  end

  @doc "Returns `true` when a target spec's `:filter` recursively references `:x`."
  def x_filter?(%{filter: filter}), do: references_x?(filter)

  defp references_x?(:x), do: true
  defp references_x?(term) when is_tuple(term), do: references_x?(Tuple.to_list(term))
  defp references_x?(term) when is_list(term), do: Enum.any?(term, &references_x?/1)
  defp references_x?(term) when is_map(term), do: references_x?(Map.values(term))
  defp references_x?(_), do: false

  @doc """
  Determines how broadly a proven mana shortage during `:pay_mana` can prune sibling
  branches in `Preme.LegalActions`.

  Returns `:targets` when the mana demand cannot vary with chosen targets or target
  divisions (any spell without target-reading self-reductions or cost-modifier filters,
  and any activated ability), or `:branch` otherwise. Callers must only apply `:targets`
  pruning to a proven mana shortage.
  """
  # Modes compose targets and effects without changing a fixed mana demand, so a target-
  # independent spell shortage holds across all target combinations for the current branch.
  def shortage_scope(
        %Prompt{continuation: {Stack, :handle_pay_mana, %{cast_ctx: cast}}},
        snapshot
      ) do
    if not reads_targets?(cast.self_reductions) and
         not Enum.any?(snapshot.rules.cost_modifiers, &reads_targets?(&1[:filter])),
       do: :targets,
       else: :branch
  end

  # Activation payment uses the announced ability cost and any cycling reduction;
  # neither depends on chosen targets or division.
  def shortage_scope(%Prompt{continuation: {Stack, :handle_activate_pay_mana, _}}, _),
    do: :targets

  def shortage_scope(_, _), do: :branch

  # Cost modifiers and self-reductions receive chosen targets through these predicate ops.
  defp reads_targets?({op, _})
       when op in [:targets_match, :targets_object, :slot, :not_in_slot, :attached_to_slot],
       do: true

  defp reads_targets?(term) when is_tuple(term), do: reads_targets?(Tuple.to_list(term))
  defp reads_targets?(terms) when is_list(terms), do: Enum.any?(terms, &reads_targets?/1)
  defp reads_targets?(term) when is_map(term), do: reads_targets?(Map.values(term))
  defp reads_targets?(_), do: false
end
