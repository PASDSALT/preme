defmodule Preme.Stack.CastCost do
  @moduledoc """
  Locks a spell's total cost (CR 601.2f), opens the spell mana-payment prompt
  window (CR 601.2g), and extracts mana and non-mana cost components from cast
  contexts and cost lists.

  Called by `Preme.Stack` (cost locking, prompt construction, and additional
  cost calculation), `Preme.Stack.CastPlans` (extracting mana and non-mana
  parts of alternative and permission costs), and `Preme.Prompt.ActionFacts`.
  `Preme.Stack` writes the locked total onto the stack object and owns the
  prompt continuation callbacks.
  """

  alias Preme.CostModifiers
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Predicate.Facts
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Stack.HandPlan
  alias Preme.Stack.SpellPayment

  @doc """
  Determines and locks the spell's total mana and non-mana costs under CR 601.2f.

  Substitutes `X` into the base and additional mana costs (skipping separate
  additional mana when `hybrid_includes_additional?` already folded it into
  `base_cost`), applies any intrinsic `:base_cost_reduction` before external
  cost modifiers, evaluates a fresh `Preme.Layers` snapshot, combines plan and
  rule-effect mana-of-any-type permissions, computes the modified total via
  `Preme.CostModifiers.compute_total_cost/4`, and orders non-mana costs via
  `Preme.Stack.HandPlan.payment_order/1` so random discards run last.

  Returns `{updated_cast_ctx, snapshot}`.
  """
  def lock(state, player_id, cast_ctx) do
    x_val = cast_ctx.x_value || 0
    raw_base_mana = ManaCost.substitute_x(cast_ctx.base_cost, x_val)

    additional_mana =
      if Map.get(cast_ctx, :hybrid_includes_additional?, false) do
        %{}
      else
        ManaCost.substitute_x(raw_additional_mana(cast_ctx), x_val)
      end

    base_mana =
      apply_base_cost_reduction(
        raw_base_mana,
        Map.get(cast_ctx, :base_cost_reduction, %{}),
        cast_ctx,
        x_val
      )

    snapshot = Layers.evaluate_snapshot(state)
    spell_obj = Map.fetch!(state.objects, cast_ctx.spell_id)
    spell_chars = Map.fetch!(snapshot.chars, cast_ctx.spell_id)

    spell_pred_ctx =
      state
      |> Facts.live(
        chars_map: snapshot.chars,
        controller_id: player_id,
        source_object_id: cast_ctx.spell_id,
        source_entity_id: :unavailable,
        source_power: :unavailable,
        choices: :unavailable
      )
      |> Facts.object_context(spell_obj)

    spend_context = %{kind: :spell, chars: spell_chars, pred_ctx: spell_pred_ctx}

    plan_mana_any? = Map.get(cast_ctx, :mana_of_any_type?, false)

    mana_any? =
      plan_mana_any? or
        RuleEffects.mana_of_any_type_for_spell?(
          snapshot.rules,
          state,
          player_id,
          spell_obj,
          spell_chars
        )

    total_res =
      CostModifiers.compute_total_cost(
        state,
        player_id,
        {cast_ctx.spell_id, spell_chars},
        base_mana: base_mana,
        additional_mana: additional_mana,
        non_mana_costs: non_mana_costs(cast_ctx),
        self_reductions: cast_ctx.self_reductions,
        chosen_targets: cast_ctx.chosen_targets,
        x_value: cast_ctx.x_value,
        snapshot: snapshot
      )

    total_mana = total_res.mana

    updated_ctx = %{
      cast_ctx
      | total_cost: total_mana,
        non_mana_costs: HandPlan.payment_order(total_res.non_mana),
        mana_of_any_type?: mana_any?,
        spend_context: spend_context
    }

    {updated_ctx, snapshot}
  end

  @doc """
  Builds and installs a `:pay_mana` prompt for `updated_ctx` (CR 601.2g) with
  mana abilities enabled, live mana-pool availability, and cost-helper options
  from `Preme.Stack.SpellPayment.helper_options/4`.

  Stores `plan_mana_any?` separately from the live `mana_of_any_type?` flag in
  the continuation so subsequent prompt refreshes can recompute rule-effect
  permissions without losing the plan's own permission.

  Returns `{:awaiting_input, player_id, prompt, next_state, events}`.
  """
  def prompt(state, player_id, updated_ctx, plan_mana_any?, {module, callback}, events, chars) do
    total_mana = updated_ctx.total_cost
    spend_context = updated_ctx.spend_context
    helpers = SpellPayment.helper_options(state, player_id, updated_ctx.spell_id, chars)
    mana_any? = updated_ctx.mana_of_any_type?
    # CR 601.2g: Always offer mana-ability window when total cost includes mana.
    player = Map.fetch!(state.players, player_id)
    {prompt_id, state} = GameState.allocate_prompt_id(state)

    prompt = %Prompt{
      id: prompt_id,
      player_id: player_id,
      kind: :pay_mana,
      message: "#{player.name}: Pay mana cost for #{updated_ctx.spell_name}.",
      allow_mana_abilities?: true,
      options:
        %{
          cost: total_mana,
          spell_id: updated_ctx.spell_id,
          pool: ManaPool.non_zero_map(player.mana_pool),
          usable_pool: ManaPool.usable_mana(player.mana_pool, spend_context),
          usable_snow_pool: ManaPool.usable_snow_by_type(player.mana_pool, spend_context),
          mana_of_any_type?: mana_any?
        }
        |> Map.merge(helpers),
      continuation:
        {module, callback,
         %{
           cast_ctx: updated_ctx,
           pre_action_state: updated_ctx.pre_action_state,
           spell_id: updated_ctx.spell_id,
           entity_id: updated_ctx.entity_id,
           cost: total_mana,
           plan_mana_of_any_type?: plan_mana_any?,
           mana_of_any_type?: mana_any?,
           spend_context: spend_context,
           deferred_target_triggers: updated_ctx.deferred_target_triggers,
           locked_abilities: updated_ctx.locked_abilities,
           mana_abilities_activated: [],
           non_reversible?: false
         }}
    }

    {:awaiting_input, player_id, prompt,
     %{state | priority_player_id: nil, pending_prompt: prompt}, events}
  end

  @doc """
  Merges all un-substituted additional mana costs recorded on `cast_ctx`
  (kicker, buyback, plan additional mana, mandatory additional costs, and
  chosen additional costs) into a single normalized mana cost map.
  """
  @spec raw_additional_mana(map()) :: ManaCost.normalized()
  def raw_additional_mana(cast_ctx) do
    kicker =
      if Map.get(cast_ctx, :kicked?, false) and is_map(Map.get(cast_ctx, :kicker_cost)),
        do: cast_ctx.kicker_cost,
        else: %{}

    buyback =
      if Map.get(cast_ctx, :buyback_paid?, false) and is_map(Map.get(cast_ctx, :buyback_mana)),
        do: cast_ctx.buyback_mana,
        else: %{}

    plan_add = Map.get(cast_ctx, :plan_additional_mana, %{})
    base_add = kicker |> ManaCost.merge(buyback) |> ManaCost.merge(plan_add)

    (Map.get(cast_ctx, :mandatory_additional_costs, []) ++
       Map.get(cast_ctx, :chosen_additional_costs, []))
    |> Enum.reduce(base_add, fn
      {:mana, mc}, acc -> ManaCost.merge(acc, mc)
      _, acc -> acc
    end)
  end

  @doc """
  Returns the mana cost map from the first `{:mana, mana_cost}` element in
  `cost`, or `nil` if `cost` contains no mana element.
  """
  def first_mana(cost) when is_list(cost) do
    Enum.find_value(cost, fn
      {:mana, mc} -> mc
      _ -> nil
    end)
  end

  @doc """
  Collects all non-mana cost elements on `cast_ctx` in announcement order:
  plan non-mana costs, mandatory additional costs, chosen additional costs,
  and buyback non-mana costs.
  """
  def non_mana_costs(cast_ctx) do
    cast_ctx.plan_non_mana ++
      non_mana(cast_ctx.mandatory_additional_costs) ++
      non_mana(cast_ctx.chosen_additional_costs) ++
      Map.get(cast_ctx, :buyback_non_mana, [])
  end

  @doc """
  Filters out `{:mana, _}` elements from a cost list, returning only non-mana
  cost elements (or `[]` for non-list inputs).
  """
  def non_mana(cost) when is_list(cost) do
    Enum.reject(cost, &match?({:mana, _}, &1))
  end

  def non_mana(_), do: []

  # CR 702.143a / CR 107.3a / CR 601.2f: Apply intrinsic alternative-cost
  # reductions (such as a foretell cost defined as the card's mana cost reduced
  # by `{2}`) after X is substituted and before external cost modifiers. When
  # hybrid selection already folded additional mana into `base_mana`, cap the
  # generic reduction to the base-cost portion so it cannot eat into additional
  # generic mana.
  defp apply_base_cost_reduction(base_mana, red, _cast_ctx, _x_val)
       when not is_map(red) or map_size(red) == 0 do
    base_mana
  end

  defp apply_base_cost_reduction(base_mana, red, cast_ctx, x_val) do
    if Map.get(cast_ctx, :hybrid_includes_additional?, false) do
      add_generic =
        cast_ctx
        |> raw_additional_mana()
        |> ManaCost.substitute_x(x_val)
        |> Map.get(:generic, 0)

      avail_base_generic = max(0, Map.get(base_mana, :generic, 0) - add_generic)
      capped_red = Map.update(red, :generic, 0, &min(&1, avail_base_generic))
      CostModifiers.subtract_mana(base_mana, capped_red, false)
    else
      CostModifiers.subtract_mana(base_mana, red, false)
    end
  end
end
