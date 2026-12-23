defmodule Preme.CostModifiers do
  @moduledoc """
  Pure four-stage spell total-cost evaluator (CR 107.1b, CR 118.7, CR 118.7a–d,
  CR 118.8, CR 118.9d, CR 601.2f, CR 613.11).

  Called by `Preme.Stack.CastCost` and `Preme.Stack.CastPlans` to lock in a
  spell's total cost in the exact order mandated by CR 601.2f:

  1. Start from the resolved base or alternative mana cost (after `X`
     substitution and any CR 601.2b hybrid/alternative choices).
  2. Add concrete additional mana costs (mandatory, chosen options, kicker) and
     all applicable `:increase` modifiers from `RuleEffects.cost_modifiers`
     (CR 118.8).
  3. Subtract applicable `:reduce` modifiers from `RuleEffects.cost_modifiers`,
     followed by the spell's own `kind: :cost_reduction` abilities (evaluated
     with `chosen_targets` from CR 601.2c and clamping dynamic signed amounts
     at `0` per CR 107.1b). Generic reductions affect only `:generic` mana,
     flooring at `0` (CR 118.7a); colored/colorless reductions reduce that
     component first and spill excess into `:generic` (CR 118.7b–d).
  4. Apply the highest applicable `:min_total_mana` floor by adding `:generic`
     mana if the resulting mana value is below the floor (CR 601.2f).
  """

  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.Player
  alias Preme.Predicate

  @typedoc """
  Locked-in total cost returned by `compute_total_cost/4`.

  - `:mana` — final normalized mana cost after all four CR 601.2f stages.
  - `:non_mana` — pass-through list of non-mana costs to pay alongside `:mana`.
  - `:resolved_base_mana` — normalized stage-1 base or alternative mana cost.
  - `:floor_applied?` — `true` if a `:min_total_mana` floor increased the cost.
  """
  @type total_cost_result :: %{
          mana: ManaCost.normalized(),
          non_mana: [term()],
          resolved_base_mana: ManaCost.normalized(),
          floor_applied?: boolean()
        }

  @doc """
  Computes the locked-in CR 601.2f total cost for spell `object_id` with
  evaluated `spell_chars` cast by `player_id`.

  ## Options

  - `:base_mana` (`t:Preme.ManaCost.normalized/0`) — resolved base or
    alternative mana cost with `X` already substituted (default `%{}`).
  - `:additional_mana` (`t:Preme.ManaCost.normalized/0`) — concrete additional
    mana from kicker, mandatory, or chosen additional costs (default `%{}`).
  - `:non_mana_costs` (`[term()]`) — non-mana costs returned unchanged in
    `:non_mana` (default `[]`).
  - `:self_reductions` (`[map()]`) — the spell's own `kind: :cost_reduction`
    abilities (default `[]`).
  - `:chosen_targets` (`%{optional(atom()) => [term()]}`) — targets selected in
    CR 601.2c, exposed to predicate filters and self-reduction expressions
    (default `%{}`).
  - `:x_value` (`non_neg_integer() | nil`) — chosen value of `X` for dynamic
    self-reduction expressions.
  - `:snapshot` (`t:Preme.Layers.snapshot/0`) — optional precomputed layer
    snapshot; computed on demand via `Preme.Layers.evaluate_snapshot/1` if
    omitted.
  """
  @spec compute_total_cost(
          GameState.t(),
          Player.id(),
          {GameObject.object_id(), map()},
          keyword()
        ) :: total_cost_result()
  def compute_total_cost(%GameState{} = state, player_id, {object_id, spell_chars}, opts \\ []) do
    snapshot = Keyword.get(opts, :snapshot) || Layers.evaluate_snapshot(state)
    rules = snapshot.rules
    base_mana = normalize_concrete(Keyword.get(opts, :base_mana, %{}))
    additional_mana = normalize_concrete(Keyword.get(opts, :additional_mana, %{}))
    non_mana_costs = Keyword.get(opts, :non_mana_costs, [])
    self_reductions = Keyword.get(opts, :self_reductions, [])
    chosen_targets = Keyword.get(opts, :chosen_targets, %{})
    x_value = Keyword.get(opts, :x_value)
    spell_obj = Map.get(state.objects, object_id)

    applicable_mods =
      Enum.filter(rules.cost_modifiers, fn mod ->
        modifier_applies?(
          state,
          mod,
          player_id,
          object_id,
          spell_obj,
          spell_chars,
          chosen_targets
        )
      end)

    # Stages 1 & 2 (CR 601.2f): base/alternative + additional mana + `:increase` modifiers.
    increases = Enum.filter(applicable_mods, &(&1.kind == :increase))

    stage2_mana =
      Enum.reduce(increases, ManaCost.merge(base_mana, additional_mana), fn mod, acc ->
        ManaCost.merge(acc, modifier_mana_delta(mod))
      end)

    # Stage 3 (CR 601.2f, CR 118.7): external `:reduce` modifiers, then spell self-reductions.
    reducers = Enum.filter(applicable_mods, &(&1.kind == :reduce))

    stage3_after_external =
      Enum.reduce(reducers, stage2_mana, fn mod, acc ->
        delta = modifier_mana_delta(mod)
        reduces_colored? = Map.get(mod, :reduces_colored?, false)
        subtract_mana(acc, delta, reduces_colored?)
      end)

    eval_ctx = %{
      controller_id: player_id,
      source_object_id: object_id,
      targets: chosen_targets,
      x_value: x_value,
      chars_map: snapshot.chars
    }

    stage3_mana =
      Enum.reduce(self_reductions, stage3_after_external, fn red, acc ->
        apply_self_reduction(state, eval_ctx, red, acc)
      end)

    # Stage 4 (CR 601.2f): enforce the highest applicable `:min_total_mana` floor.
    floor_min =
      applicable_mods
      |> Enum.filter(&(&1.kind == :min_total_mana))
      |> Enum.reduce(0, fn mod, acc -> max(acc, Map.get(mod, :amount, 0)) end)

    current_mv = ManaCost.mana_value(stage3_mana)

    {final_mana, floor_applied?} =
      if floor_min > 0 and current_mv < floor_min do
        {ManaCost.merge(stage3_mana, %{generic: floor_min - current_mv}), true}
      else
        {stage3_mana, false}
      end

    %{
      mana: final_mana,
      non_mana: non_mana_costs,
      resolved_base_mana: base_mana,
      floor_applied?: floor_applied?
    }
  end

  @doc """
  Subtracts reduction `delta` from normalized mana cost `mana` (CR 118.7a–d,
  CR 118.7g).

  Delegates to `Preme.ManaCost.subtract/3`. When `reduces_colored?` is `false`
  (the default), only `:generic` and `:S` entries in `delta` reduce `:generic`
  mana; when `true`, concrete mana-type entries reduce their matching component
  first and spill excess into `:generic`.
  """
  @spec subtract_mana(ManaCost.normalized(), map(), boolean()) :: ManaCost.normalized()
  defdelegate subtract_mana(mana, delta, reduces_colored? \\ false), to: ManaCost, as: :subtract

  # --- Cost modifier evaluation helpers ---

  defp apply_self_reduction(state, eval_ctx, red, acc_mana) do
    cond_ok? =
      case Map.get(red, :condition) do
        nil -> true
        expr -> Eval.eval_bool(state, expr, eval_ctx)
      end

    if cond_ok?, do: apply_self_reduction_delta(state, eval_ctx, red, acc_mana), else: acc_mana
  end

  defp apply_self_reduction_delta(state, eval_ctx, red, acc_mana) do
    cond do
      is_map(Map.get(red, :mana)) ->
        delta = normalize_concrete(red.mana)
        ManaCost.apply_reduction(acc_mana, delta)

      not is_nil(Map.get(red, :amount)) ->
        # CR 107.1b: Dynamic cost reduction amounts clamp at 0 if negative.
        n = max(Eval.eval_int(state, red.amount, eval_ctx), 0)
        if n > 0, do: subtract_mana(acc_mana, %{generic: n}, false), else: acc_mana

      true ->
        acc_mana
    end
  end

  defp modifier_applies?(state, mod, player_id, object_id, spell_obj, spell_chars, chosen_targets) do
    player_ok?(Map.get(mod, :players, :all), player_id) and
      filter_ok?(
        state,
        Map.get(mod, :filter, :any),
        mod,
        object_id,
        spell_obj,
        spell_chars,
        chosen_targets
      )
  end

  defp player_ok?(%MapSet{} = set, player_id), do: MapSet.member?(set, player_id)
  defp player_ok?(:all, _player_id), do: true
  defp player_ok?(_, _), do: false

  defp filter_ok?(_state, :any, _mod, _object_id, _spell_obj, _spell_chars, _chosen_targets),
    do: true

  defp filter_ok?(state, filter, mod, object_id, spell_obj, spell_chars, chosen_targets) do
    base_ctx = %{
      controller_id: Map.get(mod, :controller_id),
      source_object_id: Map.get(mod, :source_object_id),
      object_id: object_id,
      zone: :stack,
      kind: if(spell_obj, do: spell_obj.kind, else: :card),
      chosen_targets: chosen_targets
    }

    ctx =
      if spell_obj do
        Predicate.context_for_object(state, spell_obj, base_ctx)
      else
        base_ctx
      end

    Predicate.matches_object?(spell_chars, filter, ctx)
  end

  defp modifier_mana_delta(mod) do
    cond do
      is_map(Map.get(mod, :mana)) -> normalize_concrete(mod.mana)
      is_integer(Map.get(mod, :amount)) and mod.amount > 0 -> %{generic: mod.amount}
      true -> %{}
    end
  end

  defp normalize_concrete(nil), do: %{}

  defp normalize_concrete(map) when is_map(map) do
    map
    |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
    |> Map.new()
  end
end
