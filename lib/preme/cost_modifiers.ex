defmodule Preme.CostModifiers do
  @moduledoc """
  Pure 4-stage CR 601.2f total-cost evaluator (CR 107.1b, CR 118.7, CR 118.7a–d,
  CR 118.8, CR 118.9d, CR 601.2f, CR 613.11).

  Ported and adapted from `Pie.CostModifiers` (D16):
    1. Resolved base or alternative mana cost (after `X` substitution).
    2. Add additional mana costs (mandatory, chosen option, kicker) and any
       applicable `:increase` cost modifiers from `RuleEffects.cost_modifiers`.
    3. Subtract applicable `:reduce` cost modifiers from `RuleEffects.cost_modifiers`
       and the spell's own `kind: :cost_reduction` abilities (evaluated with
       `chosen_targets` so target-conditioned reductions work after CR 601.2c,
       and clamping dynamic signed sums at `max(val, 0)` per CR 107.1b).
       Generic reductions reduce ONLY `:generic` mana, flooring at `0` (CR 118.7a);
       colored/colorless reductions spill excess into `:generic` (CR 118.7b–d).
    4. Apply any `:min_total_mana` floor (CR 601.2f).
  """

  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.IR.Eval
  alias Preme.Layers
  alias Preme.ManaCost
  alias Preme.Player
  alias Preme.Predicate

  @typed_mana [:W, :U, :B, :R, :G, :C]

  @type total_cost_result :: %{
          mana: ManaCost.normalized(),
          non_mana: [term()],
          resolved_base_mana: ManaCost.normalized(),
          floor_applied?: boolean()
        }

  @doc """
  Computes the locked-in CR 601.2f total cost for a spell on `:stack`.

  `opts`:
    * `base_mana: ManaCost.normalized()` — base or alternative mana cost (X already substituted)
    * `additional_mana: ManaCost.normalized()` — concrete additional mana (kicker, mandatory/chosen additional costs)
    * `non_mana_costs: [term()]` — non-mana costs (`{:sacrifice, ...}`, `{:discard, ...}`, etc.)
    * `self_reductions: [map()]` — spell's own `kind: :cost_reduction` abilities
    * `chosen_targets: %{optional(atom()) => [TargetSpec.target_ref()]}` — targets chosen in CR 601.2c
    * `x_value: non_neg_integer() | nil`
    * `snapshot: Layers.snapshot()` — optional precomputed snapshot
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
        modifier_applies?(mod, player_id, object_id, spell_obj, spell_chars, chosen_targets)
      end)

    # Stage 1 + Stage 2: Base/Alt + Additional mana + :increase modifiers
    increases = Enum.filter(applicable_mods, &(&1.kind == :increase))

    stage2_mana =
      Enum.reduce(increases, ManaCost.merge(base_mana, additional_mana), fn mod, acc ->
        ManaCost.merge(acc, modifier_mana_delta(mod))
      end)

    # Stage 3: Subtract external :reduce modifiers + spell's own cost reductions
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

    # Stage 4: :min_total_mana floor hook (CR 601.2f)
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

  @spec subtract_mana(ManaCost.normalized(), map(), boolean()) :: ManaCost.normalized()
  defdelegate subtract_mana(mana, delta, reduces_colored? \\ false), to: ManaCost, as: :subtract

  # --- Internals ---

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
        reduces_colored? = has_typed_mana?(delta)
        subtract_mana(acc_mana, delta, reduces_colored?)

      not is_nil(Map.get(red, :amount)) ->
        # CR 107.1b: Dynamic X cost reduction cannot be negative.
        n = max(Eval.eval_int(state, red.amount, eval_ctx), 0)
        if n > 0, do: subtract_mana(acc_mana, %{generic: n}, false), else: acc_mana

      true ->
        acc_mana
    end
  end

  defp modifier_applies?(mod, player_id, object_id, spell_obj, spell_chars, chosen_targets) do
    player_ok?(Map.get(mod, :players, :all), player_id) and
      filter_ok?(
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

  defp filter_ok?(:any, _mod, _object_id, _spell_obj, _spell_chars, _chosen_targets), do: true

  defp filter_ok?(filter, mod, object_id, spell_obj, spell_chars, chosen_targets) do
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
        Predicate.context_for_object(spell_obj, base_ctx)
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

  defp has_typed_mana?(map), do: Enum.any?(@typed_mana, &(Map.get(map, &1, 0) > 0))

  defp normalize_concrete(nil), do: %{}

  defp normalize_concrete(map) when is_map(map) do
    map
    |> Enum.filter(fn {_k, v} -> is_integer(v) and v > 0 end)
    |> Map.new()
  end
end
