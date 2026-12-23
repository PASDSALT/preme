defmodule Preme.CostSolver do
  @moduledoc """
  Exact simultaneous-assignment solvers for cost-payment helpers and contested
  non-mana cost pools (CR 118.3, CR 122.1, CR 601.2h, CR 602.2b, CR 701.9a,
  CR 701.21a, CR 701.26a, CR 702.51a, CR 702.66a, CR 702.122a, CR 702.126a).

  Used across `Preme.Stack.*`, `Preme.PaymentPlanner`, and
  `Preme.Effects.OptionalPayment` to verify upfront that combined costs sharing
  limited resources can be paid simultaneously and to construct witness
  assignments for payment prompts.

  ## Responsibilities

  - **Mana-cost helper solving** (`validate_cost_helpers/6`,
    `solve_pool_with_helpers/6`, `select_lands_for_helpers/7`): jointly assigns
    convoke creatures, improvise artifacts, delve graveyard cards, floating
    mana (including snow-source `{S}` units), and candidate mana lands against
    concrete and hybrid mana costs.
  - **Disjoint object & tap/crew matching**: delegates to
    `Preme.CostSolver.Matching` (`disjoint_assignable?/1`,
    `find_disjoint_assignment/1`, `tap_with_crew_assignable?/3`,
    `find_tap_with_crew_assignment/3`).
  - **Shared-supply capacitated flow**: delegates to
    `Preme.CostSolver.Capacity` (`capacitated_assignable?/2`,
    `find_capacitated_assignment/2`).
  """

  alias Preme.ManaCost

  @typedoc "A demand `{count, candidates}` requiring `count` units satisfied from `candidates`."
  @type unit_demand :: {non_neg_integer(), [term()]}

  @color_to_mana %{
    white: :W,
    blue: :U,
    black: :B,
    red: :R,
    green: :G
  }

  @non_generic_mana_types Preme.ManaTypes.types()

  @doc """
  Validates whether convoke creatures (`convoke_colors`, each a list of
  effective card colors), `improvise_count` (generic only), `delve_count`
  (generic only), and mana pool `allocation` can jointly pay `total_cost`
  (CR 107.4h, CR 601.2h, CR 702.51a, CR 702.66a, CR 702.126a).

  Expands any `{:hybrid, a, b}` and `{:hybrid_2, c}` symbols in `total_cost`
  before solving. Convoke creatures may cover generic mana or matching colored
  symbols (never `:C` or `:S`).

  ## Options

  - `:any_type?` (`boolean()`, default `false`) — allows pool mana of any type
    to satisfy colored/colorless demands while preserving `:S` (CR 118.14).
  - `:snow_pool` (`map() | nil`) — per-type snow-source mana counts available
    in `allocation`. When omitted (`nil`), all units in `allocation` are treated
    as snow-eligible during helper matching (callers validating `{S}` against a
    real pool should pass usable snow counts explicitly or re-check the returned
    cost with `Preme.ManaPool.validate_payment_with_units/4`).

  Returns `{:ok, remaining_concrete_cost}` (the mana-pool portion to validate
  against `allocation`) or `{:error, :invalid_cost_helper_payment}`.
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
  Finds a concrete mana `allocation` drawn from `usable_pool` that, together
  with `convoke_colors`, `improvise_count`, and `delve_count`, satisfies `cost`
  (CR 601.2h, CR 702.51a, CR 702.66a, CR 702.126a).

  ## Options

  - `:any_type?` (`boolean()`, default `false`) — allows pool mana of any type
    to cover colored/colorless demands (CR 118.14).
  - `:prefer_pool` (`map()`, default `%{}`) — per-type mana counts preferred
    first when filling generic or `:any_type?` slots (e.g. restricted mana).
  - `:snow_pool` (`map() | nil`) — per-type snow-source counts in
    `usable_pool`; omitting `:snow_pool` treats all units in `usable_pool` as
    snow-eligible.

  Returns `{:ok, allocation}` or `:error` if unsatisfiable.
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
  Selects a subset of candidate mana `land_sources` whose produced mana,
  combined with `usable_pool` and convoke/improvise/delve helpers, pays `cost`
  (CR 601.2g–h).

  Each entry in `land_sources` is either `{oid, [mana_type]}` (assumed
  non-snow) or `{oid, [mana_type], snow?}` with a non-empty list of producible
  mana types.

  ## Options

  - `:any_type?` (`boolean()`, default `false`) — allows any mana type to cover
    colored/colorless demands (CR 118.14).
  - `:snow_pool` (`map() | nil`) — per-type snow-source counts in
    `usable_pool`; omitting `:snow_pool` treats all units in `usable_pool` as
    snow-eligible.

  Returns `{:ok, [{oid, chosen_mana_type}]}` or `:error` when unsatisfiable.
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
    # Fill generic shortfall from `prefer` first, then fall back to remaining pool
    # units in `:C`-first order so colorless mana is spent before more flexible colors.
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

  # Splits each pool mana type into distinct `:nonsnow` and `:snow` flow buckets
  # so non-snow units are routed to typed demands before consuming snow units
  # needed for `{S}` (CR 107.4h).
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

  # Caps total non-convoke flow into non-generic and `{S}` demands at
  # `non_convoke_limit` by adding a slack demand absorbing
  # `total_non_convoke_cap - non_convoke_limit` units from non-convoke buckets,
  # ensuring convoke creatures cover enough colored symbols that remaining
  # convoke creatures do not exceed the remaining generic cost (CR 702.51a).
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
  Returns `true` if every `{count, candidates}` demand in `demands` can be
  simultaneously satisfied using pairwise-disjoint candidates.

  Delegates to `Preme.CostSolver.Matching.disjoint_assignable?/1`.
  """
  @spec disjoint_assignable?([unit_demand()]) :: boolean()
  defdelegate disjoint_assignable?(demands), to: Preme.CostSolver.Matching

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  demand in `demands`, preserving input demand order, or returns `:error` when
  no simultaneous assignment exists.

  Delegates to `Preme.CostSolver.Matching.find_disjoint_assignment/1`.
  """
  @spec find_disjoint_assignment([unit_demand()]) :: {:ok, [[term()]]} | :error
  defdelegate find_disjoint_assignment(demands), to: Preme.CostSolver.Matching

  @doc """
  Returns `true` if every `{count, candidates}` tap demand and a crew-style
  `min_crew_power` demand over `crew_powers` (`%{oid => power}`) can be
  simultaneously satisfied using pairwise-disjoint untapped permanents
  (CR 702.122a).

  Delegates to `Preme.CostSolver.Matching.tap_with_crew_assignable?/3`.
  """
  @spec tap_with_crew_assignable?(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: boolean()
  defdelegate tap_with_crew_assignable?(demands, powers, minimum), to: Preme.CostSolver.Matching

  @doc """
  Finds a pairwise-disjoint assignment satisfying every `{count, candidates}`
  tap demand while leaving unmatched creatures in `crew_powers` with total power
  at least `min_crew_power` (CR 702.122a). Returns
  `{:ok, tap_assignments, crew_oids}` or `:error`.

  Delegates to `Preme.CostSolver.Matching.find_tap_with_crew_assignment/3`.
  """
  @spec find_tap_with_crew_assignment(
          [unit_demand()],
          %{optional(term()) => integer()},
          non_neg_integer()
        ) :: {:ok, [[term()]], [term()]} | :error
  defdelegate find_tap_with_crew_assignment(demands, powers, minimum),
    to: Preme.CostSolver.Matching

  @doc """
  Returns `true` if every `{count, bucket_keys}` demand can be simultaneously
  satisfied from `capacities` (`%{bucket_key => available_count}`), where
  multiple demands may share a bucket key up to its available capacity.

  Delegates to `Preme.CostSolver.Capacity.capacitated_assignable?/2`.
  """
  @spec capacitated_assignable?([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          boolean()
  defdelegate capacitated_assignable?(demands, capacities), to: Preme.CostSolver.Capacity

  @doc """
  Finds a capacitated allocation satisfying every `{count, bucket_keys}` demand
  from `capacities`, returning `{:ok, [%{bucket_key => taken}]}` in demand order
  or `:error` when unsatisfiable.

  Delegates to `Preme.CostSolver.Capacity.find_capacitated_assignment/2`.
  """
  @spec find_capacitated_assignment([unit_demand()], %{optional(term()) => non_neg_integer()}) ::
          {:ok, [%{optional(term()) => pos_integer()}]} | :error
  defdelegate find_capacitated_assignment(demands, capacities), to: Preme.CostSolver.Capacity
end
