defmodule Preme.Effects.NoncombatDamage do
  @moduledoc """
  Noncombat damage event builders for `Preme.Effects.VM` (CR 120.3, CR 601.2d, CR 701.14).

  Resolves recipients against a single board snapshot and delegates hit ordering to
  `Preme.Effects.DamagePlan`. A `:skip` result bypasses `Preme.EventPipeline`, whereas
  `{:batch, events}` (even when empty) completes through the normal event callback so
  `:let` bindings and payment history observe a uniform boundary.
  """
  alias Preme.{Characteristics, Events, GameObject, GameState}
  alias Preme.Effects.{DamagePlan, ExecutionContext}
  alias Preme.IR.Eval

  @typedoc "Outcome for the VM: `:skip` bypasses the pipeline; `{:batch, events}` runs it."
  @type result :: :skip | {:batch, [Events.event()]}

  @typedoc "Object ID of the damage source, or `nil` when sourceless."
  @type source :: integer() | nil

  @doc """
  Builds `{:batch, events}` for divided noncombat damage from `source` using the division map
  stored under `ctx[:divisions][slot]` (CR 601.2d, CR 608.2b).

  Evaluates `subj` without following zone moves because division keys reference original
  targets.
  """
  @spec divided(GameState.t(), source(), term(), atom(), map(), map()) :: result()
  def divided(state, source, subj, slot, ctx, env) do
    chars = Characteristics.all(state)
    # Divisions are keyed by the original references. Do not follow a move.
    refs =
      state |> Eval.resolve_refs(subj, ctx, env) |> Enum.filter(&damageable?(state, chars, &1))

    shares = get_in(ctx, [:divisions, slot]) || %{}
    batch(DamagePlan.divided(source, refs, shares))
  end

  @doc """
  Evaluates `{subject, amount_expr}` damage pairs from `source` and merges all positive-amount
  hits into a single simultaneous `{:batch, events}`.
  """
  @spec groups(GameState.t(), source(), list(), map(), map()) :: result()
  def groups(state, source, pairs, ctx, env) do
    hits =
      for {subj, expr} <- pairs,
          {:ok, n} <- [Eval.eval_int_checked(state, expr, ctx, env)],
          n > 0,
          hit <- uniform(state, [source], subj, n, ctx, env),
          do: hit

    batch(hits)
  end

  @doc """
  Resolves two battlefield creatures from `left` and `right` and builds `{:batch, events}`
  for a fight (CR 701.14), or `:skip` if either side is not a live battlefield creature.
  """
  @spec fight(GameState.t(), term(), term(), map(), map()) :: result()
  def fight(state, left, right, ctx, env) do
    with [a | _] <- Eval.resolve_objects(state, left, ctx, env),
         [b | _] <- Eval.resolve_objects(state, right, ctx, env),
         chars = Characteristics.all(state),
         {:ok, first} <- fighter(state, chars, a),
         {:ok, second} <- fighter(state, chars, b) do
      batch(DamagePlan.fight(first, second))
    else
      _ -> :skip
    end
  end

  defp fighter(state, chars, id) do
    with %GameObject{zone: :battlefield} <- state.objects[id],
         %{types: types, power: power} <- chars[id],
         true <- :creature in types do
      {:ok, {id, power}}
    else
      _ -> :none
    end
  end

  @doc """
  Evaluates `expr` and builds `{:batch, events}` dealing that damage from every source in
  `ids` to all live damageable recipients matching `subj`, or `:skip` when `ids` is empty or
  the evaluated amount is non-positive or unknown.
  """
  @spec single(GameState.t(), [source()], term(), term(), map(), map()) :: result()
  def single(state, ids, subj, expr, ctx, env) do
    case Eval.eval_int_checked(state, expr, ctx, env) do
      {:ok, n} when n > 0 and ids != [] -> batch(uniform(state, ids, subj, n, ctx, env))
      _ -> :skip
    end
  end

  defp uniform(state, ids, subj, n, ctx, env) do
    refs = Eval.resolve_recipients(state, subj, ctx, env)
    chars = Characteristics.all(state)
    live = Enum.filter(refs, &damageable?(state, chars, &1))
    DamagePlan.uniform(ids, live, GameState.apnap_order(state, include_lost?: false), n)
  end

  defp damageable?(state, _, {:player, id}), do: ExecutionContext.live_player?(state, id)

  defp damageable?(state, chars, {:object, id}) do
    with %GameObject{zone: :battlefield} <- state.objects[id],
         %Characteristics{types: types} <- chars[id] do
      Enum.any?(types, &(&1 in [:creature, :planeswalker, :battle]))
    else
      _ -> false
    end
  end

  defp damageable?(_, _, _), do: false

  defp batch(hits) do
    events =
      for {source, target, amount} <- hits do
        %Events.DealDamage{source_id: source, target: target, amount: amount, combat?: false}
      end

    {:batch, events}
  end
end
