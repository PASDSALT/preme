defmodule Preme.Stack.CastCost do
  @moduledoc """
  Determines the locked cost and prepares the spell payment window (CR 601.2f–g).
  Stack records the total on the spell and retains the continuation callbacks.
  """

  alias Preme.CostModifiers
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.Predicate
  alias Preme.Prompt
  alias Preme.RuleEffects
  alias Preme.Stack.HandPlan
  alias Preme.Stack.SpellPayment

  @doc "Return the locked cast context and the snapshot used to calculate it."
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
      Predicate.context_for_object(spell_obj, %{
        controller_id: player_id,
        source_object_id: cast_ctx.spell_id
      })

    spend_context = %{kind: :spell, chars: spell_chars, pred_ctx: spell_pred_ctx}

    plan_mana_any? = Map.get(cast_ctx, :mana_of_any_type?, false)

    mana_any? =
      plan_mana_any? or
        RuleEffects.mana_of_any_type_for_spell?(snapshot.rules, player_id, spell_obj, spell_chars)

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

  @doc "Keep the plan permission separate from the live permission used to display the prompt."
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

  @doc false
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

  def first_mana(cost) when is_list(cost) do
    Enum.find_value(cost, fn
      {:mana, mc} -> mc
      _ -> nil
    end)
  end

  def non_mana_costs(cast_ctx) do
    cast_ctx.plan_non_mana ++
      non_mana(cast_ctx.mandatory_additional_costs) ++
      non_mana(cast_ctx.chosen_additional_costs) ++
      Map.get(cast_ctx, :buyback_non_mana, [])
  end

  def non_mana(cost) when is_list(cost) do
    Enum.reject(cost, &match?({:mana, _}, &1))
  end

  def non_mana(_), do: []

  # CR 702.143a / CR 107.3a / CR 601.2f: Apply intrinsic alternative-cost reductions
  # (such as a foretell cost of the "mana cost reduced by {2}") after X is substituted into the
  # alternative cost and before external cost increases/reductions.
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
