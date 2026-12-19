defmodule Preme.PaymentPlanner.Helpers do
  @moduledoc "Candidate disjoint convoke, improvise and delve payments (CR 702.51, 702.126, 702.66)."

  alias Preme.CostSolver
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.Capacity
  alias Preme.PaymentPlanner.Choices
  alias Preme.Zones

  def enabled?(spec), do: Enum.any?(spec.helpers, &elem(&1, 1))

  # Upper bound. Count every permitted helper even if it overlaps a source or
  # another cost. Each tap can supply its maximum yield, with all of
  # its possible colors. Ignore restrictions. Unknown yields remain unbounded.
  def shortage?(state, pid, spec, entries, fixed \\ nil) do
    case Capacity.upper(state, pid, spec, entries) do
      :unknown ->
        false

      %{total: mana} = supply ->
        available = fixed || if enabled?(spec), do: resources(state, pid, spec), else: []

        colors =
          for {:convoke, id} <- available,
              chars = spec.snapshot.chars[id],
              color <- chars.colors,
              do: color

        limits = %{
          total: mana + length(available),
          mana: mana,
          types: supply,
          colors: Enum.frequencies(colors)
        }

        spec.cost
        |> ManaCost.expand_hybrid_costs()
        |> Enum.flat_map(&ManaCost.expand_hybrid_2_costs/1)
        |> Enum.all?(&short?(&1, limits, spec.any_type?))
    end
  end

  defp short?(cost, limits, any?) do
    Enum.sum(Map.values(cost)) > limits.total or
      (not any? and
         Enum.any?(cost, fn
           {:generic, _} ->
             false

           {:S, n} ->
             n > limits.mana

           {symbol, n} ->
             color = List.first(ManaCost.colors(%{symbol => 1}))
             n > Map.get(limits.types, symbol, 0) + Map.get(limits.colors, color, 0)
         end))
  end

  @residual_limit 64

  # CR 702.51, 702.126, 702.66. Each named helper pays one symbol.
  # Keep distinct remainders, not permutations. This is a proposal only.
  # Search can still try the full helper solver after real activations.
  def residuals(spec, picks) do
    costs =
      spec.cost
      |> ManaCost.expand_hybrid_costs()
      |> Enum.flat_map(&ManaCost.expand_hybrid_2_costs/1)

    Enum.reduce(picks, costs, fn pick, costs ->
      symbols = symbols(spec, pick)

      for cost <- costs,
          symbol <- symbols,
          Map.get(cost, symbol, 0) > 0,
          uniq: true do
        ManaCost.subtract(cost, %{symbol => 1}, true)
      end
      |> Enum.take(@residual_limit)
    end)
  end

  defp symbols(spec, {:convoke, id}) do
    case spec.snapshot.chars[id] do
      nil ->
        []

      chars ->
        colored =
          for type <- ManaCost.mana_types(),
              color <- ManaCost.colors(%{type => 1}),
              color in chars.colors,
              do: type

        colored ++ [:generic]
    end
  end

  defp symbols(_, _), do: [:generic]

  def grouped(picks), do: Enum.group_by(picks, &elem(&1, 0), &elem(&1, 1))

  def candidates(state, pid, spec, fixed \\ nil, prefer_pool \\ %{}) do
    pool = state.players[pid].mana_pool
    usable = ManaPool.usable_mana(pool, spec.spend_context)
    snow = ManaPool.usable_snow_by_type(pool, spec.spend_context)

    solver_opts = [
      any_type?: spec.any_type?,
      snow_pool: snow,
      prefer_pool: prefer_pool
    ]

    case fixed do
      nil -> helper_sets(state, pid, spec, usable)
      [] -> []
      picks -> [picks]
    end
    |> Stream.map(&solve(&1, spec, usable, solver_opts))
    |> Stream.reject(&is_nil/1)
  end

  defp helper_sets(state, pid, spec, usable) do
    resources = resources(state, pid, spec)
    min = max(1, Enum.sum(Map.values(spec.cost)) - Enum.sum(Map.values(usable)))
    max = min(length(resources), ManaCost.mana_value(spec.cost))

    if shortage?(state, pid, spec, []), do: [], else: Choices.subsets(resources, min, max)
  end

  defp resources(state, pid, spec) do
    perms =
      for id <- Zones.ids(state, :battlefield),
          not state.objects[id].tapped?,
          chars = spec.snapshot.chars[id],
          chars.controller_id == pid,
          {key, type, flag} <- [
            {:convoke, :creature, :has_convoke?},
            {:improvise, :artifact, :has_improvise?}
          ],
          spec.helpers[flag],
          type in chars.types,
          do: {key, id}

    if spec.helpers[:has_delve?] do
      perms ++ Enum.map(Zones.ids(state, {:graveyard, pid}), &{:delve, &1})
    else
      perms
    end
  end

  defp solve(picks, spec, pool, opts) do
    ids = Enum.map(picks, &elem(&1, 1))

    if Enum.uniq(ids) == ids and Enum.all?(ids, &Map.has_key?(spec.snapshot.chars, &1)) do
      grouped = grouped(picks)
      colors = Enum.map(grouped[:convoke] || [], &spec.snapshot.chars[&1].colors)
      artifacts = length(grouped[:improvise] || [])
      cards = length(grouped[:delve] || [])

      case CostSolver.solve_pool_with_helpers(spec.cost, colors, artifacts, cards, pool, opts) do
        {:ok, alloc} ->
          Map.merge(grouped, %{allocation: alloc, activations: [], step_details: []})

        :error ->
          nil
      end
    end
  end
end
