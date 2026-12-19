defmodule Preme.Layers.Dependency do
  @moduledoc "Orders continuous effects by timestamp and simulated dependencies (CR 613.8)."
  alias Preme.Layers.DependencySolver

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

  # Layer 6 can introduce new static abilities. Its caller recollects after a single choice.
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

  defp effect_sort_key(eff) do
    {eff.timestamp, eff.source_object_id || 0, eff.ability_index}
  end
end
