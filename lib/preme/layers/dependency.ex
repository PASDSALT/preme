defmodule Preme.Layers.Dependency do
  @moduledoc """
  Orders and applies continuous effects within a single layer or sublayer according to
  CR 613.7 (timestamp order) and CR 613.8 (dependency).

  Called by `Preme.Layers` with an `eval` callback map containing:

    * `:apply` — `(eff, working, started) -> {next_working, next_started}` to apply one
      effect to the working layer map;
    * `:snapshot` — `(working, started, eff) -> term()` returning a comparable snapshot
      of whether `eff` still exists, which objects it applies to, and what it would do to
      them (CR 613.8a).

  Delegates dependency-free fast-path classification and sink-SCC graph solving to
  `Preme.Layers.DependencySolver`.
  """

  alias Preme.Layers.DependencySolver

  @doc """
  Applies every effect in `effects` for `layer` in CR 613.7 timestamp / CR 613.8
  dependency order, returning `{working, started}`.

  Sorts `effects` by deterministic timestamp key first. When
  `Preme.Layers.DependencySolver.dependency_free_group?/2` proves no dependencies can
  exist, applies the sorted list directly; otherwise repeatedly simulates pairwise
  dependencies and applies the earliest-timestamp effect in any sink SCC until all
  effects have applied.
  """
  def apply_group(_eval, _layer, [], working, started), do: {working, started}

  def apply_group(eval, layer, effects, working, started) do
    sorted = Enum.sort_by(effects, &effect_sort_key/1)

    if DependencySolver.dependency_free_group?(layer, sorted) do
      Enum.reduce(sorted, {working, started}, fn eff, {acc_w, acc_s} ->
        eval.apply.(eff, acc_w, acc_s)
      end)
    else
      run_dependency_loop(eval, sorted, working, started)
    end
  end

  @doc """
  Selects and returns the single next effect to apply from a non-empty `remaining` list
  without applying it.

  Used by `Preme.Layers` in Layer 6, where applying one effect can add or remove static
  abilities and requires recollecting the remaining effects after every step.
  """
  def next(eval, layer, remaining, working, started) do
    sorted = Enum.sort_by(remaining, &effect_sort_key/1)

    if DependencySolver.dependency_free_group?(layer, sorted) do
      hd(sorted)
    else
      select_next_effect(eval, sorted, working, started)
    end
  end

  # CR 613.8a–c: Pick earliest-timestamp effect in any sink SCC (independent or
  # minimal dependency cycle), apply it, and repeat until all effects apply.
  defp run_dependency_loop(_eval, [], working, started), do: {working, started}

  defp run_dependency_loop(eval, [single], working, started) do
    eval.apply.(single, working, started)
  end

  defp run_dependency_loop(eval, remaining, working, started) do
    chosen = select_next_effect(eval, remaining, working, started)
    {next_working, next_started} = eval.apply.(chosen, working, started)
    rest = Enum.reject(remaining, &(&1.key == chosen.key))
    run_dependency_loop(eval, rest, next_working, next_started)
  end

  # Builds the CR 613.8a dependency graph with edge `eff_a -> eff_b` whenever applying
  # `eff_b` alone changes `eff_a`'s snapshot, then picks the earliest-timestamp effect
  # (`remaining` is already sorted) in any sink SCC (CR 613.8b).
  defp select_next_effect(eval, remaining, working, started) do
    sim_after =
      Map.new(remaining, fn eff_b ->
        {w_after, _s_after} = eval.apply.(eff_b, working, started)
        {eff_b.key, w_after}
      end)

    baselines =
      Map.new(remaining, fn eff_a ->
        {eff_a.key, eval.snapshot.(working, started, eff_a)}
      end)

    deps =
      Map.new(remaining, fn eff_a ->
        base_a = Map.fetch!(baselines, eff_a.key)

        dep_keys =
          remaining
          |> Enum.filter(fn eff_b ->
            eff_b.key != eff_a.key and
              eval.snapshot.(Map.fetch!(sim_after, eff_b.key), started, eff_a) !=
                base_a
          end)
          |> Enum.map(& &1.key)

        {eff_a.key, dep_keys}
      end)

    sink_keys = DependencySolver.sink_scc_keys(Enum.map(remaining, & &1.key), deps)
    Enum.find(remaining, &MapSet.member?(sink_keys, &1.key)) || hd(remaining)
  end

  # Deterministic CR 613.7 timestamp ordering with source object and ability-index tie-breakers.
  defp effect_sort_key(eff) do
    {eff.timestamp, eff.source_object_id || 0, eff.ability_index}
  end
end
