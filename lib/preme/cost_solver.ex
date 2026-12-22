defmodule Preme.CostSolver do
  @moduledoc """
  Pure, exact simultaneous-assignment solvers for combined non-mana costs
  (CR 118.3, CR 601.2h, CR 602.2b, CR 701.26a, CR 701.21a, CR 701.9a, CR 122.1).

  Used identically across `Preme.Stack`, `Preme.LegalActions`, and
  `Preme.PaymentPlanner` to verify upfront that all cost elements sharing a
  contested resource pool can be paid simultaneously before any prompt opens,
  and to produce valid witness assignments for multi-step prompts.
  """

  alias Preme.ManaCost

  @type unit_demand :: {non_neg_integer(), [term()]}

  @color_to_mana %{
    white: :W,
    blue: :U,
    black: :B,
    red: :R,
    green: :G
  }

  @non_generic_mana_types [:W, :U, :B, :R, :G, :C]

  @doc """
  CR 702.51a / CR 702.126a / CR 702.66a / CR 601.2h: Validates whether the given
  Convoke creatures (each represented by its effective card color list),
  Improvise count (generic only), Delve count (generic only), and mana pool
  `allocation` exactly pay `total_cost` (expanding `{:hybrid, a, b}` and
  `{:hybrid_2, c}` first).

  Returns `{:ok, remaining_concrete_cost}` (the concrete mana cost portion to be
  validated against the player's mana pool for `allocation`) or `{:error, reason}`.
  """
  @spec validate_cost_helpers(
          ManaCost.normalized(),
          [[ManaCost.card_color()]],
          non_neg_integer(),
          non_neg_integer(),
          %{optional(ManaCost.mana_type()) => non_neg_integer()},
          keyword()
        ) :: {:ok, ManaCost.normalized()} | {:error, term()}
  def validate_cost_helpers(
        total_cost,
        convoke_colors,
        improvise_count,
        delve_count,
        allocation,
        opts \\ []
      )
      when is_map(total_cost) and is_list(convoke_colors) and is_integer(improvise_count) and
             improvise_count >= 0 and is_integer(delve_count) and delve_count >= 0 and
             is_map(allocation) do
    any_type? = Keyword.get(opts, :any_type?, false)
    snow_pool = Keyword.get(opts, :snow_pool)
    generic_only_helpers = improvise_count + delve_count
    alloc_total = Enum.reduce(allocation, 0, fn {_k, v}, acc -> acc + v end)
    convoke_count = length(convoke_colors)

    expansions = expand_all_hybrids(total_cost)

    case Enum.find_value(
           expansions,
           &try_concrete_cost_with_helpers(
             &1,
             convoke_colors,
             convoke_count,
             generic_only_helpers,
             allocation,
             alloc_total,
             {any_type?, snow_pool}
           )
         ) do
      {:ok, mana_part} -> {:ok, mana_part}
      nil -> {:error, :invalid_cost_helper_payment}
    end
  end

  @doc """
  Given a mana cost, convoke creature color lists, improvise/delve counts, and a
  player's `usable_pool`, finds a valid mana `allocation` map (drawing from
  `prefer_pool` first when filling generic mana) that satisfies
  `validate_cost_helpers/6`, or returns `:error` if unsatisfiable.
  """
  @spec solve_pool_with_helpers(
          ManaCost.normalized(),
          [[atom()]],
          non_neg_integer(),
          non_neg_integer(),
          %{optional(atom()) => non_neg_integer()},
          keyword()
        ) :: {:ok, %{optional(atom()) => non_neg_integer()}} | :error
  def solve_pool_with_helpers(
        cost,
        convoke_colors,
        improvise_count,
        delve_count,
        usable_pool,
        opts \\ []
      )
      when is_map(cost) and is_list(convoke_colors) and is_integer(improvise_count) and
             is_integer(delve_count) and is_map(usable_pool) do
    any_type? = Keyword.get(opts, :any_type?, false)
    prefer_pool = Keyword.get(opts, :prefer_pool, %{})
    snow_pool = Keyword.get(opts, :snow_pool)
    convoke_count = length(convoke_colors)
    generic_only = improvise_count + delve_count
    pool_total = Enum.reduce(usable_pool, 0, fn {_k, v}, acc -> acc + max(v, 0) end)

    cost
    |> expand_all_hybrids()
    |> Enum.find_value(:error, fn concrete ->
      generic = Map.get(concrete, :generic, 0)
      snow = Map.get(concrete, :S, 0)

      non_generic_total =
        Enum.reduce(@non_generic_mana_types, 0, &(Map.get(concrete, &1, 0) + &2))

      rem_total = generic - generic_only + non_generic_total + snow
      pool_needed = rem_total - convoke_count

      if generic_only <= generic and pool_needed >= snow and pool_total >= pool_needed do
        try_pool_with_helpers(
          concrete,
          convoke_colors,
          usable_pool,
          prefer_pool,
          pool_needed,
          {any_type?, snow_pool}
        )
      else
        nil
      end
    end)
  end

  @doc """
  Given a mana cost, convoke/improvise/delve helpers, current `usable_pool`, and
  candidate land mana sources (`[{oid, [mana_type]}]` or `[{oid, [mana_type], snow?}]`),
  selects a minimal subset of lands whose mana plus `usable_pool` and helpers pays
  `cost`, returning `{:ok, [{oid, chosen_mana_type}]}` or `:error`.
  """
  @spec select_lands_for_helpers(
          ManaCost.normalized(),
          [[atom()]],
          non_neg_integer(),
          non_neg_integer(),
          %{optional(atom()) => non_neg_integer()},
          [{term(), [atom()]} | {term(), [atom()], boolean()}],
          keyword()
        ) :: {:ok, [{term(), atom()}]} | :error
  def select_lands_for_helpers(
        cost,
        convoke_colors,
        improvise_count,
        delve_count,
        usable_pool,
        land_sources,
        opts \\ []
      ) do
    any_type? = Keyword.get(opts, :any_type?, false)
    snow_pool = Keyword.get(opts, :snow_pool)
    norm_lands = Enum.map(land_sources, &normalize_land_source/1)
    convoke_count = length(convoke_colors)
    generic_only = improvise_count + delve_count
    pool_total = Enum.reduce(usable_pool, 0, fn {_k, v}, acc -> acc + max(v, 0) end)

    cost
    |> expand_all_hybrids()
    |> Enum.find_value(:error, fn concrete ->
      generic = Map.get(concrete, :generic, 0)
      snow = Map.get(concrete, :S, 0)

      non_generic_total =
        Enum.reduce(@non_generic_mana_types, 0, &(Map.get(concrete, &1, 0) + &2))

      rem_total = generic - generic_only + non_generic_total + snow
      mana_needed = rem_total - convoke_count
      lands_needed = max(mana_needed - pool_total, 0)

      if generic_only <= generic and mana_needed >= snow and length(norm_lands) >= lands_needed do
        try_lands_for_helpers(
          concrete,
          convoke_colors,
          usable_pool,
          norm_lands,
          mana_needed,
          lands_needed,
          {any_type?, snow_pool}
        )
      else
        nil
      end
    end)
  end

  defp normalize_land_source({oid, mtypes, snow?}), do: {oid, mtypes, snow? == true}
  defp normalize_land_source({oid, mtypes}), do: {oid, mtypes, false}

  defp try_pool_with_helpers(
         concrete,
         convoke_colors,
         usable_pool,
         prefer_pool,
         pool_needed,
         {any_type?, snow_pool}
       ) do
    case solve_convoke_and_pool_split(
           concrete,
           convoke_colors,
           usable_pool,
           pool_needed,
           {any_type?, snow_pool, prefer_pool}
         ) do
      {:ok, _mana_part, assigned_list} ->
        {used_from_flow, rem_pool} =
          subtract_assigned_pool_units(assigned_list, usable_pool)

        used_total = Enum.reduce(used_from_flow, 0, fn {_k, v}, acc -> acc + v end)
        rem_generic = max(pool_needed - used_total, 0)

        {final_alloc, _rem} =
          take_any_from_pool(rem_pool, prefer_pool, rem_generic, used_from_flow)

        {:ok, final_alloc}

      nil ->
        nil
    end
  end

  defp subtract_assigned_pool_units(assigned_list, usable_pool) do
    Enum.reduce(assigned_list, {%{}, usable_pool}, fn flow_map, acc ->
      Enum.reduce(flow_map, acc, fn
        {{:pool, mtype, _snow_tag}, taken}, {u_acc, p_acc} when taken > 0 ->
          {
            Map.update(u_acc, mtype, taken, &(&1 + taken)),
            Map.update!(p_acc, mtype, &max(&1 - taken, 0))
          }

        _, inner ->
          inner
      end)
    end)
  end

  defp take_any_from_pool(pool, _prefer, 0, acc), do: {acc, pool}

  defp take_any_from_pool(pool, prefer, need, acc) when need > 0 do
    # Prefer mana types present in `prefer` first, then deterministic C/W/U/B/R/G order.
    order = [:C, :W, :U, :B, :R, :G]

    {pref_acc, pref_pool, rem_need} =
      Enum.reduce(order, {acc, pool, need}, fn mtype, {a, p, n} ->
        avail = min(Map.get(p, mtype, 0), Map.get(prefer, mtype, 0))
        take = min(avail, n)

        if take > 0 do
          {Map.update(a, mtype, take, &(&1 + take)), Map.update!(p, mtype, &(&1 - take)),
           n - take}
        else
          {a, p, n}
        end
      end)

    {final_acc, final_pool, _} =
      Enum.reduce(order, {pref_acc, pref_pool, rem_need}, fn mtype, {a, p, n} ->
        take = min(Map.get(p, mtype, 0), n)

        if take > 0 do
          {Map.update(a, mtype, take, &(&1 + take)), Map.update!(p, mtype, &(&1 - take)),
           n - take}
        else
          {a, p, n}
        end
      end)

    {final_acc, final_pool}
  end

  defp try_lands_for_helpers(
         concrete,
         convoke_colors,
         usable_pool,
         land_sources,
         mana_needed,
         lands_needed,
         {any_type?, snow_pool}
       ) do
    pool_caps = pool_snow_caps(usable_pool, snow_pool)
    non_convoke_caps = Map.merge(pool_caps, land_capacities(land_sources))
    capacities = Map.merge(convoke_capacities(convoke_colors), non_convoke_caps)

    demands =
      build_land_helper_demands(
        concrete,
        convoke_colors,
        pool_caps,
        land_sources,
        any_type?
      )

    case solve_with_non_convoke_cap(demands, capacities, non_convoke_caps, mana_needed) do
      {:ok, assigned_list} ->
        {:ok, select_lands_from_assignment(concrete, assigned_list, land_sources, lands_needed)}

      :error ->
        nil
    end
  end

  defp convoke_capacities(convoke_colors) do
    convoke_colors
    |> Enum.with_index()
    |> Map.new(fn {_cs, idx} -> {{:convoke, idx}, 1} end)
  end

  defp pool_snow_caps(pool, snow_pool) do
    eff_snow = if is_map(snow_pool), do: snow_pool, else: pool

    Enum.reduce(pool, %{}, fn
      {mtype, total}, acc when is_integer(total) and total > 0 ->
        snow_amt = min(max(Map.get(eff_snow, mtype, 0), 0), total)
        nonsnow_amt = total - snow_amt

        acc
        |> then(
          &if(nonsnow_amt > 0, do: Map.put(&1, {:pool, mtype, :nonsnow}, nonsnow_amt), else: &1)
        )
        |> then(&if(snow_amt > 0, do: Map.put(&1, {:pool, mtype, :snow}, snow_amt), else: &1))

      _, acc ->
        acc
    end)
  end

  defp land_capacities(land_sources) do
    land_sources
    |> Enum.with_index()
    |> Map.new(fn {{_oid, _types, _snow?}, idx} -> {{:land, idx}, 1} end)
  end

  defp convoke_buckets_for(:C, _convoke_colors), do: []

  defp convoke_buckets_for(mtype, convoke_colors) do
    for {cs, idx} <- Enum.with_index(convoke_colors),
        Enum.any?(cs, &(Map.get(@color_to_mana, &1) == mtype)) do
      {:convoke, idx}
    end
  end

  defp pool_buckets_for(_mtype, pool_caps, true, prefer_pool) do
    pool_caps
    |> Map.keys()
    |> Enum.sort_by(fn {:pool, mt, snow_tag} ->
      {snow_tag == :snow, Map.get(prefer_pool, mt, 0) == 0, mt}
    end)
  end

  defp pool_buckets_for(mtype, pool_caps, false, _prefer_pool) do
    nonsnow =
      if Map.has_key?(pool_caps, {:pool, mtype, :nonsnow}),
        do: [{:pool, mtype, :nonsnow}],
        else: []

    snow =
      if Map.has_key?(pool_caps, {:pool, mtype, :snow}), do: [{:pool, mtype, :snow}], else: []

    nonsnow ++ snow
  end

  defp snow_pool_buckets(pool_caps, prefer_pool) do
    pool_caps
    |> Map.keys()
    |> Enum.filter(&match?({:pool, _, :snow}, &1))
    |> Enum.sort_by(fn {:pool, mt, :snow} -> {Map.get(prefer_pool, mt, 0) == 0, mt} end)
  end

  defp snow_land_buckets(land_sources) do
    for {{_oid, _mtypes, true}, idx} <- Enum.with_index(land_sources), do: {:land, idx}
  end

  defp build_land_helper_demands(
         concrete,
         convoke_colors,
         pool_caps,
         land_sources,
         any_type?
       ) do
    typed_demands =
      for mtype <- @non_generic_mana_types,
          amt = Map.get(concrete, mtype, 0),
          amt > 0 do
        land_b =
          for {{_oid, mtypes, _snow?}, idx} <- Enum.with_index(land_sources),
              any_type? or mtype in mtypes do
            {:land, idx}
          end

        {amt,
         convoke_buckets_for(mtype, convoke_colors) ++
           pool_buckets_for(mtype, pool_caps, any_type?, %{}) ++ land_b}
      end

    case Map.get(concrete, :S, 0) do
      snow when snow > 0 ->
        typed_demands ++
          [{snow, snow_pool_buckets(pool_caps, %{}) ++ snow_land_buckets(land_sources)}]

      _ ->
        typed_demands
    end
  end

  defp select_lands_from_assignment(concrete, assigned_list, land_sources, lands_needed) do
    snow = Map.get(concrete, :S, 0)
    demand_keys = active_non_generic_types(concrete) ++ if(snow > 0, do: [:S], else: [])

    chosen_lands_map =
      Enum.zip(demand_keys, assigned_list)
      |> Enum.reduce(%{}, &collect_assigned_lands(&1, land_sources, &2))

    extra_need = max(lands_needed - map_size(chosen_lands_map), 0)

    extra_lands =
      land_sources
      |> Enum.with_index()
      |> Enum.reject(fn {_src, idx} -> Map.has_key?(chosen_lands_map, idx) end)
      |> Enum.sort_by(fn {{_oid, _mtypes, snow?}, idx} -> {snow?, idx} end)
      |> Enum.take(extra_need)
      |> Enum.map(fn {{oid, mtypes, _snow?}, _idx} -> {oid, hd(mtypes)} end)

    colored_lands =
      chosen_lands_map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {idx, mtype} ->
        {oid, _, _} = Enum.at(land_sources, idx)
        {oid, mtype}
      end)

    colored_lands ++ extra_lands
  end

  defp collect_assigned_lands({mtype, flow_map}, land_sources, acc) do
    Enum.reduce(flow_map, acc, fn
      {{:land, idx}, amt}, inner when amt > 0 ->
        {_oid, mtypes, _snow?} = Enum.at(land_sources, idx)
        pick_type = if mtype in mtypes, do: mtype, else: hd(mtypes)
        Map.put(inner, idx, pick_type)

      _, inner ->
        inner
    end)
  end

  defp expand_all_hybrids(cost) do
    cost
    |> ManaCost.expand_hybrid_costs()
    |> Enum.flat_map(&ManaCost.expand_hybrid_2_costs/1)
    |> Enum.uniq()
  end

  defp try_concrete_cost_with_helpers(
         concrete,
         convoke_colors,
         convoke_count,
         generic_only_helpers,
         allocation,
         alloc_total,
         {any_type?, snow_pool}
       ) do
    generic = Map.get(concrete, :generic, 0)
    snow = Map.get(concrete, :S, 0)
    non_generic_total = Enum.reduce(@non_generic_mana_types, 0, &(Map.get(concrete, &1, 0) + &2))
    rem_total = generic - generic_only_helpers + non_generic_total + snow

    if generic_only_helpers <= generic and convoke_count + alloc_total == rem_total and
         alloc_total >= snow do
      case solve_convoke_and_pool_split(
             concrete,
             convoke_colors,
             allocation,
             alloc_total,
             {any_type?, snow_pool, %{}}
           ) do
        {:ok, mana_part, _assigned} -> {:ok, mana_part}
        nil -> nil
      end
    else
      nil
    end
  end

  defp solve_convoke_and_pool_split(
         concrete,
         convoke_colors,
         allocation,
         alloc_total,
         {any_type?, snow_pool, prefer_pool}
       ) do
    pool_caps = pool_snow_caps(allocation, snow_pool)
    capacities = Map.merge(convoke_capacities(convoke_colors), pool_caps)

    typed_demands =
      for mtype <- @non_generic_mana_types,
          amt = Map.get(concrete, mtype, 0),
          amt > 0 do
        {amt,
         convoke_buckets_for(mtype, convoke_colors) ++
           pool_buckets_for(mtype, pool_caps, any_type?, prefer_pool)}
      end

    snow = Map.get(concrete, :S, 0)

    demands =
      if snow > 0 do
        typed_demands ++ [{snow, snow_pool_buckets(pool_caps, prefer_pool)}]
      else
        typed_demands
      end

    case solve_with_non_convoke_cap(demands, capacities, pool_caps, alloc_total) do
      {:ok, assigned_list} ->
        typed_assigned = Enum.take(assigned_list, length(typed_demands))
        {:ok, reconstruct_pool_mana_part(concrete, typed_assigned, alloc_total), assigned_list}

      :error ->
        nil
    end
  end

  # Caps total non-convoke flow into non-generic + {S} demands at `non_convoke_limit` by adding
  # a slack demand absorbing `total_non_convoke_cap - non_convoke_limit` units from the
  # non-convoke buckets, guaranteeing convoke creatures pay at least `convoke_count - rem_generic`
  # non-generic mana symbols (CR 702.51a).
  defp solve_with_non_convoke_cap(demands, capacities, non_convoke_caps, non_convoke_limit) do
    non_convoke_total = Enum.reduce(non_convoke_caps, 0, fn {_k, v}, s -> s + v end)
    slack = max(non_convoke_total - non_convoke_limit, 0)

    all_demands =
      if slack > 0 do
        demands ++ [{slack, Map.keys(non_convoke_caps)}]
      else
        demands
      end

    case find_capacitated_assignment(all_demands, capacities) do
      {:ok, assigned_list} -> {:ok, Enum.take(assigned_list, length(demands))}
      :error -> :error
    end
  end

  defp reconstruct_pool_mana_part(concrete, assigned_list, alloc_total) do
    pool_non_generic =
      concrete
      |> active_non_generic_types()
      |> Enum.zip(assigned_list)
      |> Enum.reduce(%{}, &accumulate_pool_non_generic/2)

    pool_non_generic_sum = Enum.reduce(pool_non_generic, 0, fn {_k, v}, s -> s + v end)
    snow = Map.get(concrete, :S, 0)
    pool_generic = alloc_total - pool_non_generic_sum - snow

    with_generic =
      if pool_generic > 0,
        do: Map.put(pool_non_generic, :generic, pool_generic),
        else: pool_non_generic

    if snow > 0, do: Map.put(with_generic, :S, snow), else: with_generic
  end

  defp accumulate_pool_non_generic({mtype, assigned}, acc) do
    pool_used =
      Enum.reduce(assigned, 0, fn
        {{:pool, _, _}, taken}, s -> s + taken
        _, s -> s
      end)

    if pool_used > 0, do: Map.put(acc, mtype, pool_used), else: acc
  end

  defp active_non_generic_types(concrete) do
    for mtype <- @non_generic_mana_types, Map.get(concrete, mtype, 0) > 0, do: mtype
  end

  @doc """
  Returns `true` iff every `{count, candidates}` demand in `demands` can be
  simultaneously satisfied using pairwise-disjoint candidates.
  """
  @spec disjoint_assignable?([unit_demand()]) :: boolean()
  defdelegate disjoint_assignable?(demands), to: Preme.CostSolver.Matching

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  demand in `demands`, preserving input demand order, or returns `:error` when
  no simultaneous assignment exists.
  """
  @spec find_disjoint_assignment([unit_demand()]) :: {:ok, [[term()]]} | :error
  defdelegate find_disjoint_assignment(demands), to: Preme.CostSolver.Matching

  @doc """
  Returns `true` iff every `{count, candidates}` tap demand AND a Crew-style
  `min_crew_power` demand over `crew_powers` (`%{oid => power}`) can be
  simultaneously satisfied using pairwise-disjoint untapped permanents.
  """
  @spec tap_with_crew_assignable?(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: boolean()
  defdelegate tap_with_crew_assignable?(demands, powers, minimum), to: Preme.CostSolver.Matching

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  tap demand AND leaving enough unmatched creatures in `crew_powers` with total
  power at least `min_crew_power`. Returns `{:ok, tap_assignments, crew_oids}`
  or `:error`.
  """
  @spec find_tap_with_crew_assignment(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: {:ok, [[term()]], [term()]} | :error
  defdelegate find_tap_with_crew_assignment(demands, powers, minimum),
    to: Preme.CostSolver.Matching

  @doc """
  Returns `true` iff every `{count, bucket_keys}` demand can be simultaneously
  satisfied from `capacities` (`%{bucket_key => available_count}`), where
  multiple demands may share a bucket key up to its available capacity.
  """
  @spec capacitated_assignable?([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          boolean()
  def capacitated_assignable?(demands, capacities)
      when is_list(demands) and is_map(capacities) do
    match?({:ok, _}, find_capacitated_assignment(demands, capacities))
  end

  @doc """
  Finds a capacitated allocation satisfying every `{count, bucket_keys}` demand
  from `capacities`, returning `{:ok, [%{bucket_key => taken}]}` in demand order
  or `:error` when unsatisfiable.
  """
  @spec find_capacitated_assignment([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          {:ok, [%{optional(term()) => pos_integer()}]} | :error
  def find_capacitated_assignment([], _capacities), do: {:ok, []}

  def find_capacitated_assignment([{count, buckets}], capacities)
      when is_integer(count) and count >= 0 and is_map(capacities) do
    uniq = Enum.uniq(buckets)
    allocate_single_capacitated(uniq, capacities, count)
  end

  def find_capacitated_assignment(demands, capacities)
      when is_list(demands) and is_map(capacities) do
    normalized = Enum.map(demands, fn {count, buckets} -> {count, Enum.uniq(buckets)} end)

    if capacitated_bounds_ok?(normalized, capacities) do
      solve_capacitated_flow(normalized, capacities)
    else
      :error
    end
  end

  # --- Capacitated bipartite flow (for counter-removal costs) ---

  defp allocate_single_capacitated(buckets, capacities, count) do
    {alloc, rem_need} =
      Enum.reduce_while(buckets, {%{}, count}, fn bucket, {acc, need} ->
        avail = Map.get(capacities, bucket, 0)

        cond do
          need <= 0 ->
            {:halt, {acc, 0}}

          avail > 0 ->
            take = min(avail, need)
            {:cont, {Map.put(acc, bucket, take), need - take}}

          true ->
            {:cont, {acc, need}}
        end
      end)

    if rem_need == 0, do: {:ok, [alloc]}, else: :error
  end

  defp capacitated_bounds_ok?(demands, capacities) do
    per_ok? =
      Enum.all?(demands, fn {count, buckets} ->
        avail = Enum.reduce(buckets, 0, fn b, acc -> acc + Map.get(capacities, b, 0) end)
        is_integer(count) and count >= 0 and avail >= count
      end)

    if per_ok? do
      total_need = Enum.reduce(demands, 0, fn {c, _}, acc -> acc + c end)

      total_cap =
        demands
        |> Enum.reduce(MapSet.new(), fn {_, bs}, acc ->
          Enum.reduce(bs, acc, &MapSet.put(&2, &1))
        end)
        |> Enum.reduce(0, fn b, acc -> acc + Map.get(capacities, b, 0) end)

      total_need <= total_cap
    else
      false
    end
  end

  defp solve_capacitated_flow(demands, capacities) do
    adj =
      demands
      |> Enum.with_index()
      |> Map.new(fn {{_count, buckets}, idx} -> {idx, buckets} end)

    net0 = %{rem_cap: capacities, flow: %{}, bucket_in: %{}}

    result =
      demands
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, net0}, fn {{count, _buckets}, idx}, {:ok, net} ->
        case push_demand_flow(idx, count, adj, net) do
          {:ok, next_net} -> {:cont, {:ok, next_net}}
          :error -> {:halt, :error}
        end
      end)

    case result do
      {:ok, final_net} ->
        allocs =
          demands
          |> Enum.with_index()
          |> Enum.map(&extract_demand_flow(&1, final_net.flow))

        {:ok, allocs}

      :error ->
        :error
    end
  end

  defp extract_demand_flow({{_count, buckets}, idx}, flow) do
    Enum.reduce(buckets, %{}, fn b, acc ->
      case Map.get(flow, {idx, b}, 0) do
        amt when amt > 0 -> Map.put(acc, b, amt)
        _ -> acc
      end
    end)
  end

  defp push_demand_flow(_idx, 0, _adj, net), do: {:ok, net}

  defp push_demand_flow(idx, need, adj, net) do
    case find_cap_path(idx, need, adj, net, MapSet.new([{:d, idx}])) do
      {:found, delta, path, sink_bucket} ->
        next_net = apply_cap_path(net, delta, path, sink_bucket)
        push_demand_flow(idx, need - delta, adj, next_net)

      {:not_found, _visited} ->
        :error
    end
  end

  defp find_cap_path(idx, cap_in, adj, net, visited) do
    buckets = Map.fetch!(adj, idx)

    Enum.reduce_while(buckets, {:not_found, visited}, fn bucket, {:not_found, vis} ->
      visit_cap_bucket(idx, bucket, cap_in, adj, net, vis)
    end)
  end

  defp visit_cap_bucket(idx, bucket, cap_in, adj, net, vis) do
    if MapSet.member?(vis, {:b, bucket}) do
      {:cont, {:not_found, vis}}
    else
      vis1 = MapSet.put(vis, {:b, bucket})
      rem_b = Map.get(net.rem_cap, bucket, 0)
      try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, rem_b, adj, net, vis1)
    end
  end

  defp try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, rem_b, _adj, _net, _vis)
       when rem_b > 0 do
    {:halt, {:found, min(cap_in, rem_b), [{:fwd, idx, bucket}], bucket}}
  end

  defp try_cap_bucket_sink_or_reverse(idx, bucket, cap_in, _rem_b, adj, net, vis) do
    case explore_bucket_reverse(idx, bucket, cap_in, adj, net, vis) do
      {:found, _, _, _} = found -> {:halt, found}
      {:not_found, vis2} -> {:cont, {:not_found, vis2}}
    end
  end

  defp explore_bucket_reverse(idx, bucket, cap_in, adj, net, visited) do
    feeders = Map.get(net.bucket_in, bucket, MapSet.new())

    Enum.reduce_while(feeders, {:not_found, visited}, fn d2, {:not_found, vis} ->
      try_reverse_feeder(idx, bucket, d2, cap_in, adj, net, vis)
    end)
  end

  defp try_reverse_feeder(idx, bucket, d2, cap_in, adj, net, vis) do
    rev_cap = Map.get(net.flow, {d2, bucket}, 0)

    if rev_cap > 0 and not MapSet.member?(vis, {:d, d2}) do
      recurse_reverse_feeder(idx, bucket, d2, min(cap_in, rev_cap), adj, net, vis)
    else
      {:cont, {:not_found, vis}}
    end
  end

  defp recurse_reverse_feeder(idx, bucket, d2, bottleneck, adj, net, vis) do
    vis1 = MapSet.put(vis, {:d, d2})

    case find_cap_path(d2, bottleneck, adj, net, vis1) do
      {:found, delta, sub_path, sink_b} ->
        {:halt, {:found, delta, [{:fwd, idx, bucket}, {:rev, d2, bucket} | sub_path], sink_b}}

      {:not_found, vis2} ->
        {:cont, {:not_found, vis2}}
    end
  end

  defp apply_cap_path(net, delta, path, sink_bucket) do
    {flow, bucket_in} =
      Enum.reduce(path, {net.flow, net.bucket_in}, fn
        {:fwd, d, b}, {fl, bi} ->
          next_amt = Map.get(fl, {d, b}, 0) + delta
          {Map.put(fl, {d, b}, next_amt), Map.update(bi, b, MapSet.new([d]), &MapSet.put(&1, d))}

        {:rev, d, b}, {fl, bi} ->
          next_amt = Map.get(fl, {d, b}, 0) - delta

          if next_amt > 0 do
            {Map.put(fl, {d, b}, next_amt), bi}
          else
            {Map.delete(fl, {d, b}), Map.update(bi, b, MapSet.new(), &MapSet.delete(&1, d))}
          end
      end)

    rem_cap = Map.update!(net.rem_cap, sink_bucket, &(&1 - delta))
    %{net | flow: flow, bucket_in: bucket_in, rem_cap: rem_cap}
  end
end
