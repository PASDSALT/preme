defmodule Preme.Oracle.ManaPlanning do
  @moduledoc """
  Enumerates candidate explicit mana-payment plans in scenario order for
  `Preme.Oracle.StepExecutor`.

  Given an ordered list of explicit mana sources (each carrying one or more
  candidate mana abilities), the player's current mana pool map, and a target
  mana cost, computes bounded activation/choice sequences (up to 64 plans) that
  cover the remaining deficit after spending mana already in the pool. Supports
  hybrid mana expansion (CR 107.4e), mana abilities with color or combination
  choices, and cost-reduction helpers (convoke, improvise, delve) with snow mana
  and any-type spending tracking.
  """
  alias Preme.CostSolver
  alias Preme.ManaPool

  @doc """
  Enumerates up to 64 candidate `{ability_id, mana_choice}` activation plans in
  the exact source order given by `items`.

  When `plan_opts` contains non-empty `:helpers` (`:convoke`, `:improvise`, or
  `:delve`), searches pruned branch combinations validated against
  `Preme.CostSolver.solve_pool_with_helpers/6` (tracking snow mana and
  `:any_type?`). Otherwise expands hybrid symbols (CR 107.4e), subtracts
  existing pool mana first, and backtracks over fixed-source outcomes. Falls
  back to default or enumerated branch plans when no exact plan is found so the
  engine can perform final payment validation.
  """
  def plans(items, pool_map, cost, plan_opts) do
    case Map.get(plan_opts, :helpers) do
      %{convoke: conv, improvise: imp, delve: delve}
      when conv != [] or imp != [] or delve != [] ->
        plan_explicit_pay_with_helpers(items, pool_map, cost, plan_opts)

      _ ->
        plans =
          cost
          |> expand_hybrid_costs()
          |> Enum.flat_map(fn concrete_cost ->
            {specific_needed, generic_needed} = compute_deficit(pool_map, concrete_cost)
            solve_all_choices_for_fixed_sources(items, specific_needed, generic_needed, 64)
          end)
          |> Enum.uniq()
          |> Enum.take(64)

        case plans do
          [] -> [default_pay_choices(items)]
          list -> list
        end
    end
  end

  defp plan_explicit_pay_with_helpers(items, pool_map, cost, plan_opts) do
    helpers = Map.fetch!(plan_opts, :helpers)
    convoke_colors = Map.get(plan_opts, :convoke_colors, [])
    any_type? = Map.get(plan_opts, :any_type?, false)
    snow_pool = Map.get(plan_opts, :snow_pool, %{})
    improvise_count = length(helpers.improvise)
    delve_count = length(helpers.delve)

    expanded_costs = expand_hybrid_costs(cost)
    relevant_colors = relevant_colors_for_cost(expanded_costs, any_type?)
    item_branches = Enum.map(items, &dedup_item_mana_branches(&1, relevant_colors))
    suffix_bounds = compute_helper_suffix_bounds(item_branches, relevant_colors)

    search_ctx = %{
      cost: cost,
      convoke_colors: convoke_colors,
      improvise_count: improvise_count,
      delve_count: delve_count,
      any_type?: any_type?,
      helper_total: length(convoke_colors) + improvise_count + delve_count,
      convoke_color_caps: convoke_color_capacities(convoke_colors),
      expanded_reqs: Enum.map(expanded_costs, &concrete_cost_requirements/1)
    }

    init_acc = %{
      pool: pool_map,
      snow: snow_pool,
      total: map_mana_total(pool_map),
      snow_total: map_mana_total(snow_pool)
    }

    exact_plans =
      item_branches
      |> solve_helper_explicit_pay_branches(suffix_bounds, init_acc, search_ctx, 64)
      |> Enum.uniq()
      |> Enum.take(64)

    case exact_plans do
      [_ | _] ->
        exact_plans

      [] ->
        fallback_helper_explicit_pay_plans(items, item_branches, 64)
    end
  end

  defp relevant_colors_for_cost(_expanded_costs, true), do: MapSet.new()

  defp relevant_colors_for_cost(expanded_costs, false) do
    Enum.reduce(expanded_costs, MapSet.new(), &put_positive_mana_types/2)
  end

  defp put_positive_mana_types(concrete, acc) do
    Enum.reduce([:W, :U, :B, :R, :G, :C], acc, fn mt, inner ->
      if Map.get(concrete, mt, 0) > 0, do: MapSet.put(inner, mt), else: inner
    end)
  end

  defp dedup_item_mana_branches(item, relevant_colors) do
    obj = Map.get(item, :obj)
    snow? = :snow in Map.get(obj || %{}, :supertypes, [])

    Enum.flat_map(item.candidates, fn cand ->
      dedup_candidate_mana_branches(cand, obj, snow?, relevant_colors)
    end)
  end

  # Deduplicate outcomes strictly within each candidate ability (`cand.ab_id`),
  # keeping relevant-color outcomes first and at most one generic-only representative per
  # candidate ability so distinct mana abilities on the same permanent are never collapsed.
  defp dedup_candidate_mana_branches(cand, obj, snow?, relevant_colors) do
    outcomes = ability_mana_outcomes(cand.ability, obj)

    {kept_rev, _seen} =
      Enum.reduce(outcomes, {[], MapSet.new()}, fn {choice, produced}, {acc, seen} ->
        rel_proj = project_relevant_mana(produced, relevant_colors)
        total = map_mana_total(produced)
        key = {cand.ab_id, rel_proj, total}

        if MapSet.member?(seen, key) do
          {acc, seen}
        else
          entry = %{
            ab_id: cand.ab_id,
            choice: choice,
            produced: produced,
            total: total,
            snow?: snow?,
            relevant?: map_size(rel_proj) > 0,
            dynamic?: dynamic_mana_outcome?(cand.ability, produced)
          }

          {[entry | acc], MapSet.put(seen, key)}
        end
      end)

    {rel, non_rel} = kept_rev |> Enum.reverse() |> Enum.split_with(& &1.relevant?)
    rel ++ non_rel
  end

  defp project_relevant_mana(produced, relevant_colors) do
    Enum.reduce(relevant_colors, %{}, fn mt, m ->
      qty = Map.get(produced, mt, 0)
      if qty > 0, do: Map.put(m, mt, qty), else: m
    end)
  end

  defp dynamic_mana_outcome?(nil, _produced), do: false
  defp dynamic_mana_outcome?(_ab, produced), do: map_size(produced) == 0

  defp convoke_color_capacities(convoke_colors) do
    Enum.reduce(convoke_colors, %{}, &add_convoke_color_caps/2)
  end

  defp add_convoke_color_caps(colors, acc) do
    color_map = %{white: :W, blue: :U, black: :B, red: :R, green: :G}

    colors
    |> Enum.uniq()
    |> Enum.reduce(acc, fn c, inner ->
      case Map.get(color_map, c) do
        nil -> inner
        mt -> Map.update(inner, mt, 1, &(&1 + 1))
      end
    end)
  end

  defp concrete_cost_requirements(concrete) do
    colors =
      Enum.reduce([:W, :U, :B, :R, :G, :C], %{}, fn mt, acc ->
        qty = Map.get(concrete, mt, 0)
        if qty > 0, do: Map.put(acc, mt, qty), else: acc
      end)

    snow = Map.get(concrete, :S, 0)
    generic = Map.get(concrete, :generic, 0)
    color_total = Enum.reduce(colors, 0, fn {_k, v}, s -> s + v end)
    %{total: generic + snow + color_total, snow: snow, colors: colors}
  end

  defp compute_helper_suffix_bounds(item_branches, relevant_colors) do
    zero = %{total: 0, snow: 0, by_color: Map.new(relevant_colors, &{&1, 0})}

    item_branches
    |> Enum.reverse()
    |> Enum.scan(zero, fn branches, next_bound ->
      merge_suffix_bound(item_branch_upper_bound(branches, relevant_colors), next_bound)
    end)
    |> Enum.reverse()
    |> Kernel.++([zero])
  end

  defp item_branch_upper_bound(branches, relevant_colors) do
    init = %{total: 0, snow: 0, by_color: Map.new(relevant_colors, &{&1, 0})}

    Enum.reduce(branches, init, fn b, acc ->
      item_total = if b.dynamic?, do: :unbounded, else: b.total
      item_snow = if b.snow?, do: item_total, else: 0

      %{
        total: max_bound(acc.total, item_total),
        snow: max_bound(acc.snow, item_snow),
        by_color: update_color_bounds(acc.by_color, b)
      }
    end)
  end

  defp update_color_bounds(by_color, b) do
    Map.new(by_color, fn {c, cur_max} ->
      c_val = if b.dynamic?, do: :unbounded, else: Map.get(b.produced, c, 0)
      {c, max_bound(cur_max, c_val)}
    end)
  end

  defp merge_suffix_bound(a, b) do
    %{
      total: add_bound(a.total, b.total),
      snow: add_bound(a.snow, b.snow),
      by_color:
        Map.new(a.by_color, fn {c, av} -> {c, add_bound(av, Map.get(b.by_color, c, 0))} end)
    }
  end

  defp max_bound(:unbounded, _), do: :unbounded
  defp max_bound(_, :unbounded), do: :unbounded
  defp max_bound(a, b), do: max(a, b)

  defp add_bound(:unbounded, _), do: :unbounded
  defp add_bound(_, :unbounded), do: :unbounded
  defp add_bound(a, b), do: a + b

  defp bound_gte?(_have, :unbounded, _need), do: true
  defp bound_gte?(have, rem_max, need), do: have + rem_max >= need

  defp map_mana_total(m), do: Enum.reduce(m, 0, fn {_k, v}, s -> s + max(v, 0) end)

  defp add_produced_to_pool(pool, produced) do
    Map.merge(pool, produced, fn _k, v1, v2 -> v1 + v2 end)
  end

  defp any_concrete_reachable?(acc, suffix_bound, ctx) do
    Enum.any?(ctx.expanded_reqs, fn req ->
      bound_gte?(acc.total + ctx.helper_total, suffix_bound.total, req.total) and
        bound_gte?(acc.snow_total, suffix_bound.snow, req.snow) and
        (ctx.any_type? or
           Enum.all?(req.colors, fn {c, need} ->
             have = Map.get(acc.pool, c, 0) + Map.get(ctx.convoke_color_caps, c, 0)
             bound_gte?(have, Map.get(suffix_bound.by_color, c, 0), need)
           end))
    end)
  end

  defp solve_helper_explicit_pay_branches(_branches, _suffixes, _acc, _ctx, limit)
       when limit <= 0,
       do: []

  defp solve_helper_explicit_pay_branches([], _suffixes, acc, ctx, _limit) do
    case CostSolver.solve_pool_with_helpers(
           ctx.cost,
           ctx.convoke_colors,
           ctx.improvise_count,
           ctx.delve_count,
           acc.pool,
           any_type?: ctx.any_type?,
           snow_pool: acc.snow
         ) do
      {:ok, _alloc} -> [[]]
      :error -> []
    end
  end

  defp solve_helper_explicit_pay_branches(
         [branches | rest_branches],
         [cur_suffix | rest_suffixes],
         acc,
         ctx,
         limit
       ) do
    if any_concrete_reachable?(acc, cur_suffix, ctx) do
      expand_helper_branch_list(branches, rest_branches, rest_suffixes, acc, ctx, limit)
    else
      []
    end
  end

  defp expand_helper_branch_list(branches, rest_branches, rest_suffixes, acc, ctx, limit) do
    Enum.reduce_while(branches, [], fn b, found_acc ->
      rem_limit = limit - length(found_acc)

      if rem_limit <= 0 do
        {:halt, found_acc}
      else
        next_acc = advance_helper_mana_acc(acc, b)

        tails =
          solve_helper_explicit_pay_branches(
            rest_branches,
            rest_suffixes,
            next_acc,
            ctx,
            rem_limit
          )

        {:cont, found_acc ++ Enum.map(tails, &[{b.ab_id, b.choice} | &1])}
      end
    end)
  end

  defp advance_helper_mana_acc(acc, b) do
    %{
      pool: add_produced_to_pool(acc.pool, b.produced),
      snow: if(b.snow?, do: add_produced_to_pool(acc.snow, b.produced), else: acc.snow),
      total: acc.total + b.total,
      snow_total: acc.snow_total + if(b.snow?, do: b.total, else: 0)
    }
  end

  defp fallback_helper_explicit_pay_plans(items, item_branches, limit) do
    enumerated = enumerate_branch_plans(item_branches, limit)
    default = default_pay_choices(items)

    if default in enumerated do
      enumerated
    else
      Enum.take(enumerated ++ [default], limit)
    end
  end

  defp enumerate_branch_plans(_branches, limit) when limit <= 0, do: []
  defp enumerate_branch_plans([], _limit), do: [[]]

  defp enumerate_branch_plans([branches | rest], limit) do
    Enum.reduce_while(branches, [], fn b, acc ->
      rem_limit = limit - length(acc)

      if rem_limit <= 0 do
        {:halt, acc}
      else
        tails = enumerate_branch_plans(rest, rem_limit)
        {:cont, acc ++ Enum.map(tails, &[{b.ab_id, b.choice} | &1])}
      end
    end)
  end

  defp default_pay_choices(items) do
    Enum.map(items, fn %{candidates: [first | _]} ->
      {first.ab_id, default_choice_for_ability(first.ability)}
    end)
  end

  # Mana already in the player's mana pool is spent first (for both specific and
  # generic/snow requirements), leaving only the remaining deficit for newly
  # activated sources.
  defp compute_deficit(pool_map, cost) do
    {specific_needed, remaining_pool_total} =
      Enum.reduce(ManaPool.mana_types(), {%{}, 0}, fn mt, {def_acc, rem_total} ->
        have = Map.get(pool_map, mt, 0)
        need = Map.get(cost, mt, 0)

        if have >= need do
          {def_acc, rem_total + (have - need)}
        else
          {Map.put(def_acc, mt, need - have), rem_total}
        end
      end)

    {specific_needed,
     max(Map.get(cost, :generic, 0) + Map.get(cost, :S, 0) - remaining_pool_total, 0)}
  end

  @doc """
  Returns the list of `{choice_or_nil, produced_mana_map}` outcomes a compiled
  mana ability can produce for `obj`.

  Handles fixed mana, chosen-color mana (reading `obj.choices.color`), tracked
  mana, single-color or combination mana choices, and sequential (`:seq`)
  effects. Unrecognized or dynamic effects yield `[{nil, %{}}]`.
  """
  def ability_mana_outcomes(%{effect: {:add_mana, {:chosen, :color}, amt}}, obj)
      when is_integer(amt) and amt > 0 do
    case chosen_color_to_mana_type(obj) do
      nil -> [{nil, %{}}]
      mt -> [{nil, %{mt => amt}}]
    end
  end

  def ability_mana_outcomes(%{effect: {:add_mana, {:chosen, :color}, amt, _opts}}, obj)
      when is_integer(amt) and amt > 0 do
    case chosen_color_to_mana_type(obj) do
      nil -> [{nil, %{}}]
      mt -> [{nil, %{mt => amt}}]
    end
  end

  def ability_mana_outcomes(%{effect: {:add_mana, mt, amt}}, _obj)
      when is_atom(mt) and is_integer(amt) and amt > 0 do
    [{nil, %{mt => amt}}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana, mt, amt, _opts}}, _obj)
      when is_atom(mt) and is_integer(amt) and amt > 0 do
    [{nil, %{mt => amt}}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana, map, mult}}, _obj)
      when is_map(map) and is_integer(mult) and mult > 0 do
    produced = Map.new(map, fn {mt, n} -> {mt, n * mult} end)
    [{nil, produced}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana, map, mult, _opts}}, _obj)
      when is_map(map) and is_integer(mult) and mult > 0 do
    produced = Map.new(map, fn {mt, n} -> {mt, n * mult} end)
    [{nil, produced}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana_tracked, mt, amt, _spec}}, _obj)
      when is_atom(mt) and is_integer(amt) and amt > 0 do
    [{nil, %{mt => amt}}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana_tracked, map, mult, _spec}}, _obj)
      when is_map(map) and is_integer(mult) and mult > 0 do
    produced = Map.new(map, fn {mt, n} -> {mt, n * mult} end)
    [{nil, produced}]
  end

  def ability_mana_outcomes(%{effect: {:add_mana_choice, allowed, amt}}, _obj)
      when is_list(allowed) and is_integer(amt) and amt > 0 do
    Enum.map(allowed, fn mt -> {mt, %{mt => amt}} end)
  end

  def ability_mana_outcomes(
        %{effect: {:add_mana_choice, allowed, amt, %{any_combination?: true}}},
        _obj
      )
      when is_list(allowed) and is_integer(amt) and amt > 0 do
    Enum.map(ManaPool.type_combinations(allowed, amt), fn combo ->
      {combo, Enum.frequencies(combo)}
    end)
  end

  def ability_mana_outcomes(%{effect: {:add_mana_choice, allowed, amt, _opts}}, _obj)
      when is_list(allowed) and is_integer(amt) and amt > 0 do
    Enum.map(allowed, fn mt -> {mt, %{mt => amt}} end)
  end

  def ability_mana_outcomes(%{effect: {:seq, ops}}, obj) when is_list(ops) do
    Enum.reduce(ops, [{nil, %{}}], fn op, acc ->
      op_outcomes = ability_mana_outcomes(%{effect: op}, obj)

      for {c1, m1} <- acc, {c2, m2} <- op_outcomes do
        {c1 || c2, Map.merge(m1, m2, fn _k, v1, v2 -> v1 + v2 end)}
      end
    end)
  end

  def ability_mana_outcomes(_, _obj), do: [{nil, %{}}]

  defp chosen_color_to_mana_type(%{choices: %{color: :white}}), do: :W
  defp chosen_color_to_mana_type(%{choices: %{color: :blue}}), do: :U
  defp chosen_color_to_mana_type(%{choices: %{color: :black}}), do: :B
  defp chosen_color_to_mana_type(%{choices: %{color: :red}}), do: :R
  defp chosen_color_to_mana_type(%{choices: %{color: :green}}), do: :G
  defp chosen_color_to_mana_type(_), do: nil

  defp default_choice_for_ability(%{effect: {:add_mana_choice, [first | _], _}}), do: first

  defp default_choice_for_ability(%{
         effect: {:add_mana_choice, [first | _], amt, %{any_combination?: true}}
       })
       when is_integer(amt) and amt > 0,
       do: List.duplicate(first, amt)

  defp default_choice_for_ability(%{effect: {:add_mana_choice, [first | _], _, _}}), do: first

  defp default_choice_for_ability(%{effect: {:seq, ops}}) when is_list(ops) do
    Enum.find_value(ops, &default_choice_for_ability(%{effect: &1}))
  end

  defp default_choice_for_ability(_), do: nil

  defp apply_produced(specific, generic, produced) do
    {next_spec, leftover} =
      Enum.reduce(produced, {specific, 0}, fn {mt, qty}, {spec_acc, extra} ->
        need = Map.get(spec_acc, mt, 0)

        cond do
          need == 0 ->
            {spec_acc, extra + qty}

          qty >= need ->
            {Map.delete(spec_acc, mt), extra + (qty - need)}

          true ->
            {Map.put(spec_acc, mt, need - qty), extra}
        end
      end)

    {next_spec, max(generic - leftover, 0)}
  end

  # Exact backtracking for explicit `pay`: every listed source is activated once.
  defp solve_all_choices_for_fixed_sources(_items, _spec, _gen, limit) when limit <= 0, do: []

  defp solve_all_choices_for_fixed_sources([], spec, 0, _limit) when map_size(spec) == 0,
    do: [[]]

  defp solve_all_choices_for_fixed_sources([], _spec, _gen, _limit), do: []

  defp solve_all_choices_for_fixed_sources([src | rest], spec, gen, limit) do
    obj = Map.get(src, :obj)

    Enum.reduce_while(src.candidates, [], fn cand, acc ->
      rem_limit = limit - length(acc)

      if rem_limit <= 0 do
        {:halt, acc}
      else
        found = solve_all_fixed_candidate(cand, obj, rest, spec, gen, rem_limit)
        {:cont, acc ++ found}
      end
    end)
  end

  defp solve_all_fixed_candidate(cand, obj, rest, spec, gen, limit) do
    cand.ability
    |> ability_mana_outcomes(obj)
    |> Enum.reduce_while([], fn {choice, produced}, acc ->
      rem_limit = limit - length(acc)

      if rem_limit <= 0 do
        {:halt, acc}
      else
        {ns, ng} = apply_produced(spec, gen, produced)
        tails = solve_all_choices_for_fixed_sources(rest, ns, ng, rem_limit)
        {:cont, acc ++ Enum.map(tails, &[{cand.ab_id, choice} | &1])}
      end
    end)
  end

  @doc """
  Expands every hybrid mana symbol (`{:hybrid, a, b}` and `{:hybrid_2, c}`) in
  `cost` into all equivalent concrete mana cost maps (CR 107.4e).
  """
  def expand_hybrid_costs(cost) do
    {hybrids, base} =
      Enum.split_with(cost, fn {k, _} ->
        match?({:hybrid, _, _}, k) or match?({:hybrid_2, _}, k)
      end)

    Enum.reduce(hybrids, [Map.new(base)], &expand_hybrid_symbol/2)
  end

  defp expand_hybrid_symbol({{:hybrid, a, b}, n}, acc) do
    for m <- acc, k <- n..0//-1 do
      m
      |> add_mana_count(a, k)
      |> add_mana_count(b, n - k)
    end
  end

  defp expand_hybrid_symbol({{:hybrid_2, c}, n}, acc) do
    for m <- acc, k <- n..0//-1 do
      m
      |> add_mana_count(c, k)
      |> add_mana_count(:generic, 2 * (n - k))
    end
  end

  defp add_mana_count(map, _mt, 0), do: map
  defp add_mana_count(map, mt, count), do: Map.update(map, mt, count, &(&1 + count))
end
