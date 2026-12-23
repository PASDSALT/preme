defmodule Preme.PaymentPlanner.D1Solver do
  @moduledoc """
  Exact plain-flow graph construction, solving, and filter-first plan
  extraction for `Preme.PaymentPlanner`.

  Models every self-contained mana construct that integral network flow (plus
  bounded choice-of-bundles enumeration) solves with mathematical exactness:

    * initial mana pool partitioned via `Preme.ManaPool.unit_class_counts/1`
      and priced by CR 106.6 bonus-tag categories,
    * single-use 1-mana self-only sources (`:single`, including multi-outcome
      mutually exclusive sources with per-outcome edge costs),
    * single-use fixed-bundle self-only sources (`:bundle`),
    * single-use choice-of-bundles self-only sources (`:bundle_choice`,
      pruned by outcome equivalence class and grouped into multiset streams
      when the Cartesian product exceeds 64 combinations),
    * compact `independent_colors` multi-mana choices sharing one activation
      capacity,
    * single-use 1-for-1 self-only filters (`:filter`, including `{S}`),
    * CR 106.6 restriction edges decided via `Preme.ManaPool.restriction_allows?/2`,
    * CR 107.4h snow hubs (`{:m_outer, type, snow?}`) and `{:demand, :S}`,
    * native CR 107.4e hybrid demand nodes, `{2/X}` branch expansion, and
      CR 118.14 `any_type?` collapse.

  Minimum-cost solves minimize a strictly separated lexicographic integer
  policy objective (from highest penalty to lowest): sacrifice > counter
  removal > filter > creature > artifact/other > land > unrestricted source >
  source flexibility > yield > object-ID rank > newly made mana over floating
  pool mana > feeding bonus-tagged mana into a filter > wasting unused pool
  bonuses > spending ordinary units over bonus-earning units > unit spend
  order (restricted before unrestricted, colorless before colored, non-snow
  before snow).
  """

  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.Flow
  alias Preme.PaymentPlanner.Prober

  @mana_types Preme.ManaTypes.types()
  @max_bundle_combinations 64
  @choice_budget 4096
  @fallback_attempts 64

  # Strictly separated exact-integer policy-cost radices enforcing a total
  # lexicographic preference order across permanent tiers, flexibility, yield,
  # deterministic object-ID tie-breaking, pool-first spending, bonus-tag
  # preservation (CR 106.6), and unit spend costs.
  @tier_sacrifice Integer.pow(10, 60)
  @tier_counter Integer.pow(10, 56)
  @tier_filter Integer.pow(10, 52)
  @tier_creature Integer.pow(10, 48)
  @tier_artifact Integer.pow(10, 44)
  @tier_land Integer.pow(10, 40)

  @unrestricted_weight Integer.pow(10, 36)
  @flex_weight Integer.pow(10, 32)
  @yield_weight Integer.pow(10, 26)
  @oid_weight Integer.pow(10, 20)
  @made_mana_weight Integer.pow(10, 15)
  @tagged_filter_weight Integer.pow(10, 11)
  @unused_bonus_weight Integer.pow(10, 7)
  @ordinary_unit_weight Integer.pow(10, 5)

  @unit_restricted_colorless_nonsnow 10
  @unit_restricted_colorless_snow 11
  @unit_restricted_colored_nonsnow 12
  @unit_restricted_colored_snow 13
  @unit_unrestricted_colorless_nonsnow 100
  @unit_unrestricted_colorless_snow 101
  @unit_unrestricted_colored_nonsnow 102
  @unit_unrestricted_colored_snow 103
  @min_unit_spend_cost 10

  @typedoc """
  Flow-eligible source descriptor with all `:bundle_choice` sources already
  resolved into fixed `:bundle` entries.
  """
  @type expanded_d1_source ::
          %{
            kind: :single,
            oid: integer(),
            land?: boolean(),
            creature?: boolean(),
            outcomes: [Prober.outcome()]
          }
          | %{
              optional(:flex) => pos_integer(),
              kind: :bundle,
              oid: integer(),
              land?: boolean(),
              creature?: boolean(),
              outcome: Prober.outcome()
            }
          | %{
              kind: :filter,
              oid: integer(),
              land?: boolean(),
              creature?: boolean(),
              filter_spend_context: map() | nil,
              outcomes: [Prober.outcome()]
            }

  @typedoc """
  Self-contained source descriptor accepted by the flow solver before
  `:bundle_choice` expansion.
  """
  @type d1_source ::
          expanded_d1_source()
          | %{
              kind: :bundle_choice,
              oid: integer(),
              land?: boolean(),
              creature?: boolean(),
              outcomes: [Prober.outcome()]
            }

  @typedoc """
  Executable payment plan extracted from a flow solution.

  `:fallback?` is an internal flag set when the per-unit heuristic fallback was
  used instead of exact fixed-charge bundle enumeration; `Search.resolve/6`
  strips it and runs post-solve activation pruning.
  """
  @type extracted_plan :: %{
          optional(:fallback?) => boolean(),
          activations: [Preme.PaymentPlanner.activation()],
          allocation: ManaPool.allocation(),
          unit_allocation: ManaPool.unit_allocation(),
          step_details: [Preme.PaymentPlanner.step_detail()]
        }

  @doc """
  Expands any `:bundle_choice` sources into fixed `:bundle` combinations after
  keeping one representative outcome per equivalence class of outcomes that
  differ only in colors not named by `cost` (or irrelevant under `spend_context`,
  `any_type?`, and admitted filters).

  Small products are lists. Larger products are streams of outcome counts
  for interchangeable sources. A truncated stream carries an explicit tag.
  """
  @spec expand_bundle_choices(
          [d1_source()],
          ManaCost.normalized(),
          map(),
          boolean(),
          ManaPool.t() | nil
        ) ::
          {:ok | :partial, Enumerable.t()}
  def expand_bundle_choices(d1_sources, cost, spend_context, any_type?, pool \\ nil) do
    case all_choices(d1_sources, cost, spend_context, any_type?, pool) do
      {status, stream} when not is_list(stream) and not is_nil(pool) ->
        # Bound both the cheap scan and the substantially more expensive
        # flow solves. Keep late combinations that pass the color test.
        candidates =
          stream
          |> Stream.take(@choice_budget)
          |> prefilter(pool, cost, any_type?)
          |> Enum.take(@fallback_attempts + 1)

        coverage = if length(candidates) > @fallback_attempts, do: :partial, else: status
        {coverage, Stream.take(candidates, @fallback_attempts)}

      {:partial, stream} ->
        {:partial, Stream.take(stream, @choice_budget)}

      complete ->
        complete
    end
  end

  # A fixed combination cannot supply a named color beyond its actual yield.
  # Give every flexible unit and the entire pool to each color independently.
  # Filters can convert even a fixed yield, so leave those to flow.
  defp prefilter(stream, pool, cost, any_type?) do
    demands = color_demands(pool, cost, any_type?)
    Stream.filter(stream, &possible_colors?(&1, demands))
  end

  defp color_demands(_, _, true), do: []

  defp color_demands(pool, cost, false) do
    floating = ManaPool.total(pool)
    for {type, n} <- cost, type in @mana_types, n > floating, do: {type, n - floating}
  end

  defp possible_colors?(_, []), do: true

  defp possible_colors?(combo, demands) do
    Enum.any?(combo, &(&1.kind == :filter)) or
      Enum.all?(demands, fn {type, n} ->
        Enum.sum_by(combo, &color_limit(&1, type)) >= n
      end)
  end

  defp color_limit(%{kind: :single}, _), do: 1
  defp color_limit(%{outcome: %{independent_colors: _, total_yield: n}}, _), do: n
  defp color_limit(%{outcome: outcome}, type), do: ManaPool.count(outcome.mana_added, type)

  # The boolean and two-valued low-level APIs have no way to report a
  # cutoff. Only callers that can retain uncertainty use a bounded stream.
  defp all_choices(d1_sources, cost, spend_context, any_type?, pool) do
    {choices, fixed} = Enum.split_with(d1_sources, &(&1.kind == :bundle_choice))

    if choices == [] do
      {:ok, [fixed]}
    else
      expand_choice_groups(choices, fixed, cost, spend_context, any_type?, pool)
    end
  end

  @doc """
  Returns the set of mana types explicitly named by `cost` (including both
  halves of any hybrid symbol), or the empty set when `any_type?` is `true`.
  """
  @spec named_cost_types(ManaCost.normalized(), boolean()) :: MapSet.t(ManaCost.mana_type())
  def named_cost_types(_cost, true), do: MapSet.new()

  def named_cost_types(cost, false) do
    Enum.reduce(cost, MapSet.new(), fn
      {mt, n}, acc when mt in @mana_types and is_integer(n) and n > 0 ->
        MapSet.put(acc, mt)

      {{:hybrid, a, b}, n}, acc when is_integer(n) and n > 0 ->
        acc |> MapSet.put(a) |> MapSet.put(b)

      {{:hybrid_2, c}, n}, acc when is_integer(n) and n > 0 ->
        MapSet.put(acc, c)

      _, acc ->
        acc
    end)
  end

  @doc """
  Checks exact flow feasibility (`max_flow == total_demand`) using Edmonds-Karp,
  expanding any `{2/X}` branches (CR 107.4e) and stopping at the first expanded
  combination that pays `cost`.
  """
  @spec feasible?(ManaPool.t(), [d1_source()], ManaCost.normalized(), map(), boolean()) ::
          boolean()
  def feasible?(%ManaPool{} = pool, d1_sources, cost, spend_context, any_type?) do
    if ManaCost.has_hybrid_2?(cost) do
      cost
      |> ManaCost.expand_hybrid_2_costs()
      |> Enum.any?(&feasible_non_hybrid_2?(pool, d1_sources, &1, spend_context, any_type?))
    else
      feasible_non_hybrid_2?(pool, d1_sources, cost, spend_context, any_type?)
    end
  end

  defp feasible_non_hybrid_2?(pool, d1_sources, cost, spend_context, any_type?) do
    demand = ManaCost.mana_value(cost)

    if demand == 0 do
      true
    else
      {_, combos} = all_choices(d1_sources, cost, spend_context, any_type?, pool)
      feasible_any?(pool, combos, cost, spend_context, any_type?)
    end
  end

  @doc """
  Returns `true` if any expanded combination pays `cost`, stopping at the first
  combination that pays.
  """
  @spec feasible_any?(
          ManaPool.t(),
          Enumerable.t(),
          ManaCost.normalized(),
          map(),
          boolean()
        ) ::
          boolean()
  def feasible_any?(%ManaPool{} = pool, combos, cost, spend_context, any_type?) do
    if ManaCost.has_hybrid_2?(cost) do
      cost
      |> ManaCost.expand_hybrid_2_costs()
      |> Enum.any?(&feasible_any_non_hybrid_2?(pool, combos, &1, spend_context, any_type?))
    else
      feasible_any_non_hybrid_2?(pool, combos, cost, spend_context, any_type?)
    end
  end

  defp feasible_any_non_hybrid_2?(pool, combos, cost, spend_context, any_type?) do
    demand = ManaCost.mana_value(cost)

    candidates = if is_list(combos), do: combos, else: prefilter(combos, pool, cost, any_type?)

    demand == 0 or
      Enum.any?(
        candidates,
        &single_combo_feasible?(pool, &1, cost, spend_context, any_type?, demand)
      )
  end

  @doc """
  Computes a minimum-policy-cost integral flow payment using fixed-charge bundle
  enumeration plus SSAP (falling back to per-unit bundle SSAP with
  unsaturated-bundle refinement past `#{@max_bundle_combinations}` active-bundle
  states) and extracts the cheapest plan.
  """
  @spec solve(ManaPool.t(), [d1_source()], ManaCost.normalized(), map(), boolean()) ::
          {:ok, extracted_plan()} | :infeasible
  def solve(%ManaPool{} = pool, d1_sources, cost, spend_context, any_type?) do
    {_, combos} = all_choices(d1_sources, cost, spend_context, any_type?, pool)

    solve_combinations(pool, combos, cost, spend_context, any_type?)
  end

  @doc """
  Computes the minimum-policy-cost integral flow payment across already-expanded
  source combinations and `{2/X}` branches, extracting ordered activations,
  step details, and outer allocation.
  """
  @spec solve_combinations(
          ManaPool.t(),
          Enumerable.t(),
          ManaCost.normalized(),
          map(),
          boolean()
        ) ::
          {:ok, extracted_plan()} | :infeasible
  def solve_combinations(
        %ManaPool{} = pool,
        combos,
        cost,
        spend_context,
        any_type?
      ) do
    branches = expand_cost_branches(cost)

    if Enum.any?(branches, &(ManaCost.mana_value(&1) == 0)) do
      {:ok, empty_plan()}
    else
      oid_ranks = compute_oid_ranks(combos)
      sctxs = Enum.map(branches, &solve_ctx(&1, pool, spend_context, any_type?, oid_ranks))

      case combos |> build_bundle_enumeration(oid_ranks) |> cheapest_plan(sctxs) do
        {_cost, plan} -> {:ok, plan}
        nil -> :infeasible
      end
    end
  end

  defp cheapest_plan({:exact, non_bundles, states}, sctxs),
    do: Enum.reduce(sctxs, nil, &solve_branch(non_bundles, states, &1, &2))

  defp cheapest_plan({:fallback, combos}, sctxs),
    do: combos |> fallback_plans(sctxs) |> Enum.min_by(&elem(&1, 0), fn -> nil end)

  defp solve_ctx(branch, pool, spend_context, any_type?, oid_ranks) do
    %{
      pool: pool,
      cost: branch,
      demand: ManaCost.mana_value(branch),
      color_demands: color_demands(pool, branch, any_type?),
      spend_context: spend_context,
      any_type?: any_type?,
      oid_ranks: oid_ranks
    }
  end

  defp expand_cost_branches(cost) do
    if ManaCost.has_hybrid_2?(cost) do
      cost |> ManaCost.expand_hybrid_2_costs() |> Enum.sort_by(&ManaCost.mana_value/1)
    else
      [cost]
    end
  end

  defp empty_plan do
    %{activations: [], allocation: %{}, unit_allocation: %{}, step_details: []}
  end

  defp solve_branch(non_bundles, sorted_states, sctx, best) do
    base_supply = supply_upper_bound(sctx.pool, non_bundles)

    Enum.reduce_while(sorted_states, best, fn {fixed_cost, active_bundles}, acc ->
      min_possible = fixed_cost + sctx.demand * @min_unit_spend_cost

      cond do
        not is_nil(acc) and min_possible >= elem(acc, 0) ->
          {:halt, acc}

        base_supply + bundles_yield(active_bundles) < sctx.demand ->
          {:cont, acc}

        true ->
          combo = active_bundles ++ non_bundles
          {:cont, solve_exact_state(combo, fixed_cost, sctx, acc)}
      end
    end)
  end

  # Past the exact cap a plan need not be the cheapest, so a few attempts after the first
  # valid plan are enough. Each combination is tried on every `{2/X}` branch in turn.
  defp fallback_plans(combos, sctxs) do
    {plans, _} =
      combos
      |> Stream.flat_map(fn combo -> Enum.map(sctxs, &{combo, &1}) end)
      |> Enum.reduce_while({[], @fallback_attempts}, &attempt_fallback/2)

    Enum.reverse(plans)
  end

  defp attempt_fallback({combo, sctx}, {plans, left}) do
    plans =
      case solve_fallback_combination(combo, sctx) do
        nil -> plans
        {cost, plan} -> [{cost, Map.put(plan, :fallback?, true)} | plans]
      end

    cond do
      plans == [] -> {:cont, {plans, left}}
      left > 1 -> {:cont, {plans, left - 1}}
      true -> {:halt, {plans, 0}}
    end
  end

  @doc """
  Computes any feasible integral flow payment for a single expanded combination
  using fast max-flow (falling back to SSAP only if a zero-cost filter cycle
  forms in the positive forward edges).

  Used in `:witness` mode so legal-action feasibility checks stop at the first
  combination that pays instead of minimizing policy cost across all
  combinations.
  """
  @spec solve_witness(
          ManaPool.t(),
          [expanded_d1_source()],
          ManaCost.normalized(),
          map(),
          boolean()
        ) ::
          {:ok, extracted_plan()} | :infeasible
  def solve_witness(%ManaPool{} = pool, combo, cost, spend_context, any_type?) do
    if ManaCost.has_hybrid_2?(cost) do
      cost
      |> ManaCost.expand_hybrid_2_costs()
      |> Enum.find_value(:infeasible, fn branch ->
        find_witness_branch(pool, combo, branch, spend_context, any_type?)
      end)
    else
      solve_witness_non_hybrid_2(pool, combo, cost, spend_context, any_type?)
    end
  end

  defp find_witness_branch(pool, combo, branch, spend_context, any_type?) do
    case solve_witness_non_hybrid_2(pool, combo, branch, spend_context, any_type?) do
      {:ok, _} = ok -> ok
      :infeasible -> nil
    end
  end

  defp solve_witness_non_hybrid_2(pool, combo, cost, spend_context, any_type?) do
    demand = ManaCost.mana_value(cost)

    cond do
      demand == 0 ->
        {:ok, %{activations: [], allocation: %{}, unit_allocation: %{}, step_details: []}}

      supply_upper_bound(pool, combo) < demand ->
        :infeasible

      true ->
        {graph, build_ctx} = build_graph(pool, combo, cost, spend_context, any_type?)

        case Flow.max_flow(graph, :source, :sink, demand) do
          {^demand, final_graph} ->
            extract_witness_or_ssap(graph, final_graph, build_ctx, demand)

          _ ->
            :infeasible
        end
    end
  end

  @doc """
  Computes all feasible integral flow plans across already-expanded combinations
  and `{2/X}` branches, deduplicated and ordered globally by ascending plan
  policy cost.

  Used as a fallback only if the cheapest plan fails engine verification.
  """
  @spec solve_combinations_ranked(
          ManaPool.t(),
          Enumerable.t(),
          ManaCost.normalized(),
          map(),
          boolean()
        ) ::
          [extracted_plan()]
  def solve_combinations_ranked(
        %ManaPool{} = pool,
        combos,
        cost,
        spend_context,
        any_type?
      ) do
    branches = expand_cost_branches(cost)

    if Enum.any?(branches, &(ManaCost.mana_value(&1) == 0)) do
      [empty_plan()]
    else
      oid_ranks = compute_oid_ranks(combos)
      sctxs = Enum.map(branches, &solve_ctx(&1, pool, spend_context, any_type?, oid_ranks))

      case build_bundle_enumeration(combos, oid_ranks) do
        {:exact, non_bundles, states} ->
          Enum.flat_map(sctxs, &rank_branch(non_bundles, states, &1))

        {:fallback, combos} ->
          fallback_plans(combos, sctxs)
      end
      |> dedup_ranked_plans()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))
    end
  end

  defp rank_branch(non_bundles, sorted_states, sctx) do
    base_supply = supply_upper_bound(sctx.pool, non_bundles)

    Enum.flat_map(sorted_states, fn {fixed_cost, active_bundles} ->
      if base_supply + bundles_yield(active_bundles) < sctx.demand do
        []
      else
        rank_exact_state(active_bundles, non_bundles, fixed_cost, sctx)
      end
    end)
  end

  defp rank_exact_state(active_bundles, non_bundles, fixed_cost, sctx) do
    combo = active_bundles ++ non_bundles
    demand = sctx.demand

    {graph, build_ctx} =
      build_graph(sctx.pool, combo, sctx.cost, sctx.spend_context, sctx.any_type?,
        oid_ranks: sctx.oid_ranks,
        bundle_cost_mode: :fixed_external
      )

    with {:ok, ^demand, final_graph} <- Flow.min_cost_max_flow(graph, :source, :sink, demand),
         pos_edges = Flow.positive_forward_edges(final_graph),
         true <- all_active_bundles_used?(pos_edges, active_bundles),
         {:ok, plan} <- extract_plan_from_edges(pos_edges, build_ctx) do
      [{fixed_cost + flow_edges_cost(pos_edges), plan}]
    else
      _ -> []
    end
  end

  defp dedup_ranked_plans(cost_plan_pairs) do
    cost_plan_pairs
    |> Enum.reduce(%{}, fn {plan_cost, plan}, acc ->
      Map.update(acc, plan, plan_cost, &min(&1, plan_cost))
    end)
    |> Enum.map(fn {plan, plan_cost} -> {plan_cost, plan} end)
  end

  defp extract_witness_or_ssap(graph, final_graph, build_ctx, demand) do
    pos_edges = Flow.positive_forward_edges(final_graph)

    case extract_plan_from_edges(pos_edges, build_ctx) do
      {:ok, plan} ->
        {:ok, plan}

      :infeasible ->
        case Flow.min_cost_max_flow(graph, :source, :sink, demand) do
          {:ok, ^demand, ssap_graph} ->
            ssap_graph |> Flow.positive_forward_edges() |> extract_plan_from_edges(build_ctx)

          _ ->
            :infeasible
        end
    end
  end

  # --- Bundle-Choice Pruning & Combination Enumeration ---

  defp expand_choice_groups(choices, fixed, cost, spend_context, any_type?, pool) do
    named_types = named_cost_types(cost, any_type?)
    filters = build_filter_matchers(fixed)

    pruned_per_source =
      choices
      |> Enum.sort_by(& &1.oid)
      |> Enum.map(&prune_bundle_choice(&1, named_types, spend_context, filters))

    if within_combination_cap?(pruned_per_source, @max_bundle_combinations) do
      combos =
        pruned_per_source
        |> cartesian_product()
        |> Enum.map(&(&1 ++ fixed))

      {:ok, combos}
    else
      bounds =
        if not is_nil(pool) and filters == [] and not any_type?,
          do: supply_upper_bound(pool, fixed)

      grouped_choices(pruned_per_source, fixed, cost, bounds)
    end
  end

  defp grouped_choices(options, fixed, cost, bounds) do
    # Permuting identical supplies cannot change feasibility. Each used
    # activation supplies at least one path ending at an outer demand.
    groups =
      options |> Enum.group_by(&choice_signature/1) |> Enum.sort() |> Enum.map(&elem(&1, 1))

    max_used = ManaCost.mana_value(cost)
    groups = Enum.map(groups, &Enum.take(&1, max_used)) |> Enum.reject(&(&1 == []))

    case reserve_required_colors(groups, fixed, cost, bounds) do
      :shortage -> {:ok, []}
      {groups, fixed} -> grouped_stream(groups, fixed)
    end
  end

  defp grouped_stream(groups, fixed) do
    count =
      Enum.reduce(groups, 1, fn group, acc ->
        acc * multiset_count(length(group), length(hd(group)))
      end)

    stream = choice_stream(groups, fixed)
    {if(count > @choice_budget, do: :partial, else: :ok), stream}
  end

  # A homogeneous group may have a uniquely capable outcome for a color.
  # Even giving every other source that color leaves a minimum number of
  # copies forced. Reserve the lowest ids before enumerating the remainder.
  # Filters and as-though spending invalidate the color bound.
  defp reserve_required_colors([group], fixed, cost, bound) when is_integer(bound) do
    forced =
      if Enum.all?(
           hd(group),
           &(is_nil(&1.outcome[:independent_colors]) and single_type(&1.outcome) != nil)
         ) do
        hd(group)
        |> Enum.with_index()
        |> Enum.group_by(fn {src, _} -> single_type(src.outcome) end)
        |> Enum.sort()
        |> Enum.flat_map(&forced_copies(&1, cost, bound, length(group)))
      else
        []
      end

    if length(forced) > length(group) do
      :shortage
    else
      {chosen, rest} = Enum.split(group, length(forced))
      pinned = Enum.zip_with(chosen, forced, &Enum.at/2)
      {if(rest == [], do: [], else: [rest]), pinned ++ fixed}
    end
  end

  defp reserve_required_colors(groups, fixed, _, _), do: {groups, fixed}

  defp single_type(outcome) do
    case Map.keys(ManaPool.non_zero_map(outcome.mana_added)) do
      [type] -> type
      _ -> nil
    end
  end

  defp forced_copies({type, [{src, i}]}, cost, bound, size) when type in @mana_types do
    need = max(Map.get(cost, type, 0) - bound, 0)
    n = src.outcome.total_yield
    List.duplicate(i, min(size + 1, div(need + n - 1, n)))
  end

  defp forced_copies(_, _, _, _), do: []

  defp choice_signature(options) do
    Enum.map(options, fn src ->
      {src.land?, src.creature?, src.flex, Map.drop(src.outcome, [:oid, :ab_id])}
    end)
  end

  defp multiset_count(n, k) do
    Enum.reduce(1..n//1, 1, fn i, acc -> div(acc * (k + i - 1), i) end)
  end

  defp choice_stream([], acc), do: [acc]
  defp choice_stream([group | rest], acc), do: assign_group(group, 0, rest, acc)
  defp assign_group([], _, rest, acc), do: choice_stream(rest, acc)

  defp assign_group([options | tail], first, rest, acc) do
    options
    |> Enum.with_index()
    |> Enum.drop(first)
    |> Stream.flat_map(fn {option, index} -> assign_group(tail, index, rest, [option | acc]) end)
  end

  defp build_filter_matchers(fixed) do
    fixed
    |> Enum.filter(&(&1.kind == :filter))
    |> Enum.sort_by(& &1.oid)
    |> Enum.map(fn f ->
      %{
        accepted_types: accepted_filter_input_types(f.outcomes),
        requires_snow_input?: filter_requires_snow_input?(f.outcomes),
        spend_context: f.filter_spend_context
      }
    end)
  end

  defp prune_bundle_choice(src, named_types, spend_context, filters) do
    flex = distinct_output_types_count(src.outcomes)

    src.outcomes
    |> Enum.reduce({[], MapSet.new()}, fn outcome, {kept, seen} ->
      sig = bundle_outcome_class(outcome, named_types, spend_context, filters)

      if MapSet.member?(seen, sig) do
        {kept, seen}
      else
        bundle = %{
          kind: :bundle,
          oid: src.oid,
          land?: src.land?,
          creature?: src.creature?,
          flex: flex,
          outcome: outcome
        }

        {[bundle | kept], MapSet.put(seen, sig)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp bundle_outcome_class(outcome, named_types, spend_context, filters) do
    groups = ManaPool.unit_class_counts(outcome.mana_added)
    outcome_flex = groups |> Enum.map(fn {{t, _r, _s}, _c} -> t end) |> Enum.uniq() |> length()

    canon_groups =
      groups
      |> Enum.map(fn {{type, restriction, snow?}, count} ->
        canon_type =
          cond do
            type == :C -> :C
            MapSet.member?(named_types, type) -> type
            true -> :other_color
          end

        restricted? = not is_nil(restriction)
        outer_usable? = unit_usable?(type, restriction, spend_context)

        filter_mask =
          Enum.map(filters, fn f ->
            (not f.requires_snow_input? or snow?) and
              MapSet.member?(f.accepted_types, type) and
              unit_usable?(type, restriction, f.spend_context)
          end)

        {canon_type, restricted?, snow?, outer_usable?, filter_mask, count}
      end)
      |> Enum.sort()

    {
      outcome.total_yield,
      outcome[:independent_colors],
      outcome_flex,
      non_auto_outcome_tier(outcome),
      ManaPool.tags(outcome.mana_added) != [],
      canon_groups
    }
  end

  defp within_combination_cap?(lists, cap) do
    Enum.reduce_while(lists, 1, fn list, acc ->
      next = acc * length(list)
      if next > cap, do: {:halt, false}, else: {:cont, next}
    end) != false
  end

  defp cartesian_product([]), do: [[]]

  defp cartesian_product([head | tail]) do
    rest = cartesian_product(tail)
    for item <- head, combo <- rest, do: [item | combo]
  end

  defp single_combo_feasible?(pool, combo, cost, spend_context, any_type?, demand) do
    if supply_upper_bound(pool, combo) < demand do
      false
    else
      {graph, _ctx} = build_graph(pool, combo, cost, spend_context, any_type?)
      {flow, _final} = Flow.max_flow(graph, :source, :sink, demand)
      flow == demand
    end
  end

  defp compute_oid_ranks(combos) do
    combos
    |> Enum.take(1)
    |> Enum.flat_map(&Enum.map(&1, fn s -> s.oid end))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.with_index()
    |> Map.new()
  end

  defp build_bundle_enumeration(stream, _) when not is_list(stream), do: {:fallback, stream}
  defp build_bundle_enumeration([], _oid_ranks), do: {:exact, [], [{0, []}]}

  defp build_bundle_enumeration(combos, oid_ranks) do
    non_bundles = combos |> hd() |> Enum.reject(&(&1.kind == :bundle))

    bundles_by_oid =
      combos
      |> Enum.flat_map(&Enum.filter(&1, fn s -> s.kind == :bundle end))
      |> Enum.group_by(& &1.oid)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {_oid, list} -> [:inactive | Enum.uniq_by(list, & &1.outcome)] end)

    if within_combination_cap?(bundles_by_oid, @max_bundle_combinations) do
      sorted_states =
        bundles_by_oid
        |> cartesian_product()
        |> Enum.map(fn state ->
          active = Enum.reject(state, &(&1 == :inactive))
          fixed_cost = Enum.reduce(active, 0, &(&2 + bundle_fixed_cost(&1, oid_ranks)))
          {fixed_cost, active}
        end)
        |> Enum.sort_by(fn {fixed_cost, active} -> {fixed_cost, length(active)} end)

      {:exact, non_bundles, sorted_states}
    else
      {:fallback, combos}
    end
  end

  defp bundles_yield(bundles) do
    Enum.reduce(bundles, 0, fn %{outcome: %{total_yield: y}}, acc -> acc + y end)
  end

  defp solve_exact_state(combo, fixed_cost, sctx, best) do
    demand = sctx.demand

    {graph, build_ctx} =
      build_graph(sctx.pool, combo, sctx.cost, sctx.spend_context, sctx.any_type?,
        oid_ranks: sctx.oid_ranks,
        bundle_cost_mode: :fixed_external
      )

    case Flow.min_cost_max_flow(graph, :source, :sink, demand) do
      {:ok, ^demand, final_graph} ->
        pos_edges = Flow.positive_forward_edges(final_graph)
        total_cost = fixed_cost + flow_edges_cost(pos_edges)
        maybe_update_best_plan(pos_edges, total_cost, build_ctx, best)

      _ ->
        best
    end
  end

  defp solve_fallback_combination(combo, sctx) do
    demand = sctx.demand

    if supply_upper_bound(sctx.pool, combo) < demand or
         not possible_colors?(combo, sctx.color_demands) do
      nil
    else
      {graph, build_ctx} =
        build_graph(sctx.pool, combo, sctx.cost, sctx.spend_context, sctx.any_type?,
          oid_ranks: sctx.oid_ranks,
          bundle_cost_mode: :per_unit
        )

      case Flow.min_cost_max_flow(graph, :source, :sink, demand) do
        {:ok, ^demand, final_graph} ->
          pos_edges = Flow.positive_forward_edges(final_graph)

          true_cost = edges_policy_cost(pos_edges, build_ctx)
          best = maybe_update_best_plan(pos_edges, true_cost, build_ctx, nil)
          refine_fallback_unsaturated_bundles(combo, pos_edges, build_ctx, sctx, best)

        _ ->
          nil
      end
    end
  end

  # When per-unit bundle pricing leaves leftover capacity on an already-activated
  # bundle while tapping another permanent, re-solve once with those bundles'
  # fixed activation cost sunk (0 supply edge cost) and keep the lower true cost.
  defp refine_fallback_unsaturated_bundles(combo, pos_edges, build_ctx, sctx, best) do
    used_flow_by_bundle = bundle_flow_totals(pos_edges)

    if any_unsaturated_bundle?(used_flow_by_bundle, build_ctx) do
      used_oids = MapSet.new(Map.keys(used_flow_by_bundle))
      reduced = Enum.filter(combo, &(&1.kind != :bundle or MapSet.member?(used_oids, &1.oid)))
      demand = sctx.demand

      {graph, ref_ctx} =
        build_graph(sctx.pool, reduced, sctx.cost, sctx.spend_context, sctx.any_type?,
          oid_ranks: sctx.oid_ranks,
          bundle_cost_mode: :fixed_external
        )

      case Flow.min_cost_max_flow(graph, :source, :sink, demand) do
        {:ok, ^demand, final_graph} ->
          ref_edges = Flow.positive_forward_edges(final_graph)

          ref_cost = edges_policy_cost(ref_edges, ref_ctx)
          maybe_update_best_plan(ref_edges, ref_cost, ref_ctx, best)

        _ ->
          best
      end
    else
      best
    end
  end

  defp bundle_flow_totals(pos_edges) do
    Enum.reduce(pos_edges, %{}, fn
      %{from: {:bundle, oid, _}, flow: flow}, acc when flow > 0 ->
        Map.update(acc, oid, flow, &(&1 + flow))

      _, acc ->
        acc
    end)
  end

  defp any_unsaturated_bundle?(used_flow_by_bundle, build_ctx) do
    Enum.any?(used_flow_by_bundle, fn {oid, used_flow} ->
      %{outcome: %{total_yield: y}} = Map.fetch!(build_ctx.directs_by_oid, oid)
      used_flow < y
    end)
  end

  defp flow_edges_cost(pos_edges) do
    Enum.reduce(pos_edges, 0, fn edge, acc -> acc + edge.flow * edge.cost end)
  end

  defp all_active_bundles_used?(_pos_edges, []), do: true

  defp all_active_bundles_used?(pos_edges, active_bundles) do
    used_oids =
      Enum.reduce(pos_edges, MapSet.new(), fn
        %{from: {:bundle, oid, _}}, acc -> MapSet.put(acc, oid)
        _, acc -> acc
      end)

    Enum.all?(active_bundles, &MapSet.member?(used_oids, &1.oid))
  end

  defp maybe_update_best_plan(pos_edges, candidate_cost, build_ctx, best) do
    if is_nil(best) or candidate_cost < elem(best, 0) do
      case extract_plan_from_edges(pos_edges, build_ctx) do
        {:ok, plan} -> {candidate_cost, plan}
        :infeasible -> best
      end
    else
      best
    end
  end

  defp edges_policy_cost(pos_edges, build_ctx) do
    {direct_outcomes, filter_outcomes, unit_and_tag_cost} =
      Enum.reduce(pos_edges, {%{}, %{}, 0}, &accumulate_edge_policy_cost/2)

    direct_cost =
      Enum.reduce(direct_outcomes, 0, fn {oid, outcome}, acc ->
        src = Map.fetch!(build_ctx.directs_by_oid, oid)
        acc + direct_activation_cost(src, outcome, build_ctx.oid_ranks)
      end)

    filter_cost =
      Enum.reduce(filter_outcomes, 0, fn {f_oid, outcome}, acc ->
        %{source: src} = Map.fetch!(build_ctx.filters_by_oid, f_oid)
        acc + filter_activation_cost(src, outcome, build_ctx.oid_ranks)
      end)

    direct_cost + filter_cost + unit_and_tag_cost +
      made_mana_spent(pos_edges) * build_ctx.made_mana_cost
  end

  defp made_mana_spent(pos_edges) do
    Enum.reduce(pos_edges, 0, fn
      %{from: :source, to: {:pool, _, _}}, acc -> acc
      %{from: :source, flow: flow}, acc -> acc + flow
      _, acc -> acc
    end)
  end

  defp accumulate_edge_policy_cost(edge, {directs, filters, unit_acc}) do
    case {edge.to, edge.meta} do
      {{:pool, _, _}, _} ->
        {directs, filters, unit_acc + edge.flow * edge.cost}

      {{:m_outer, _, _}, {:pool_unit, mt, restr, snow?, _}} ->
        {directs, filters, unit_acc + edge.flow * unit_spend_cost(mt, restr, snow?)}

      {{:m_outer, _, _}, {:single_outcome, oid, outcome, mt, restr, snow?}} ->
        {Map.put_new(directs, oid, outcome), filters,
         unit_acc + edge.flow * unit_spend_cost(mt, restr, snow?)}

      {{:m_outer, _, _}, {:bundle_outcome, oid, outcome, mt, restr, snow?}} ->
        {Map.put_new(directs, oid, outcome), filters,
         unit_acc + edge.flow * unit_spend_cost(mt, restr, snow?)}

      {{:m_outer, _, _}, {:filter_outcome, f_oid, outcome, mt, restr, snow?}} ->
        {directs, Map.put_new(filters, f_oid, outcome),
         unit_acc + edge.flow * unit_spend_cost(mt, restr, snow?)}

      {{:filter_in, _}, {:to_filter, upstream_meta, mt, restr, snow?}} ->
        tag_cost = if tagged_outcome?(upstream_meta), do: @tagged_filter_weight, else: 0
        next_unit = unit_acc + edge.flow * (unit_spend_cost(mt, restr, snow?) + tag_cost)
        record_upstream_activation(upstream_meta, directs, filters, next_unit)

      _ ->
        {directs, filters, unit_acc}
    end
  end

  defp record_upstream_activation({:single_outcome, oid, outcome, _, _, _}, directs, filters, u),
    do: {Map.put_new(directs, oid, outcome), filters, u}

  defp record_upstream_activation({:bundle_outcome, oid, outcome, _, _, _}, directs, filters, u),
    do: {Map.put_new(directs, oid, outcome), filters, u}

  defp record_upstream_activation(
         {:filter_outcome, f_oid, outcome, _, _, _},
         directs,
         filters,
         u
       ),
       do: {directs, Map.put_new(filters, f_oid, outcome), u}

  defp record_upstream_activation(_other, directs, filters, u), do: {directs, filters, u}

  defp direct_activation_cost(%{kind: :bundle} = src, _outcome, oid_ranks) do
    bundle_fixed_cost(src, oid_ranks)
  end

  defp direct_activation_cost(
         %{kind: :single, oid: oid, outcomes: outcomes} = src,
         outcome,
         ranks
       ) do
    rank = Map.fetch!(ranks, oid)
    flex = distinct_output_types_count(outcomes)

    permanent_base_cost(src) +
      non_auto_outcome_tier(outcome) +
      outcome_unrestricted_cost(outcome) +
      flex * @flex_weight +
      @yield_weight +
      rank * @oid_weight
  end

  defp filter_activation_cost(%{oid: oid, outcomes: outcomes}, outcome, oid_ranks) do
    rank = Map.fetch!(oid_ranks, oid)
    flex = distinct_output_types_count(outcomes)

    @tier_filter +
      non_auto_outcome_tier(outcome) +
      outcome_unrestricted_cost(outcome) +
      flex * @flex_weight +
      @yield_weight +
      rank * @oid_weight
  end

  # --- Upper Bound Precheck ---

  defp supply_upper_bound(pool, d1_sources) do
    pool_total = ManaPool.total(pool)

    Enum.reduce(d1_sources, pool_total, fn
      %{kind: :single}, acc -> acc + 1
      %{kind: :bundle, outcome: %{total_yield: y}}, acc -> acc + y
      %{kind: :filter}, acc -> acc
    end)
  end

  # --- Graph Construction ---

  defp build_graph(pool, d1_sources, cost, spend_context, any_type?, opts \\ []) do
    sorted_sources = Enum.sort_by(d1_sources, & &1.oid)

    oid_ranks =
      Keyword.get_lazy(opts, :oid_ranks, fn ->
        sorted_sources |> Enum.with_index() |> Map.new(fn {s, idx} -> {s.oid, idx} end)
      end)

    bundle_cost_mode = Keyword.get(opts, :bundle_cost_mode, :per_unit)

    {filters, directs} = Enum.split_with(sorted_sources, &(&1.kind == :filter))

    filter_infos =
      Enum.map(filters, fn f ->
        %{
          source: f,
          oid: f.oid,
          rank: Map.fetch!(oid_ranks, f.oid),
          in_node: {:filter_in, f.oid},
          out_node: {:filter_out, f.oid},
          spend_context: f.filter_spend_context,
          accepted_types: accepted_filter_input_types(f.outcomes),
          requires_snow_input?: filter_requires_snow_input?(f.outcomes)
        }
      end)

    # Mana already in the pool is spent before mana the plan makes. The charge stands on
    # the supply edges, so a filter's output counts as the mana that went into it. It
    # ranks below every choice of permanents: a permanent is never used to spend the pool.
    made_mana_cost = if ManaPool.total(pool) > 0, do: @made_mana_weight, else: 0

    build_ctx = %{
      made_mana_cost: made_mana_cost,
      spend_context: spend_context,
      any_type?: any_type?,
      oid_ranks: oid_ranks,
      bundle_cost_mode: bundle_cost_mode,
      filters: filter_infos,
      directs_by_oid: Map.new(directs, &{&1.oid, &1}),
      filters_by_oid: Map.new(filter_infos, &{&1.oid, &1})
    }

    graph =
      Flow.new()
      |> add_demand_edges(cost, any_type?)
      |> add_pool_edges(pool, build_ctx)
      |> add_direct_edges(directs, build_ctx)
      |> add_filter_edges(filter_infos, build_ctx)

    {graph, build_ctx}
  end

  defp add_demand_edges(graph, cost, true) do
    snow = Map.get(cost, :S, 0)
    generic = ManaCost.mana_value(cost) - snow

    g1 =
      if generic > 0 do
        g = Flow.add_edge(graph, {:demand, :generic}, :sink, generic, 0)

        Enum.reduce(@mana_types, g, fn mt, acc ->
          acc
          |> Flow.add_edge(
            {:m_outer, mt, false},
            {:demand, :generic},
            generic,
            0,
            {:outer_pay, mt}
          )
          |> Flow.add_edge(
            {:m_outer, mt, true},
            {:demand, :generic},
            generic,
            0,
            {:outer_pay, mt}
          )
        end)
      else
        graph
      end

    if snow > 0 do
      add_snow_demand_edges(g1, snow)
    else
      g1
    end
  end

  defp add_demand_edges(graph, cost, false) do
    cost
    |> Enum.sort_by(&demand_sort_key/1)
    |> Enum.reduce(graph, fn
      {:generic, n}, g when is_integer(n) and n > 0 ->
        g1 = Flow.add_edge(g, {:demand, :generic}, :sink, n, 0)

        Enum.reduce(@mana_types, g1, fn mt, acc ->
          acc
          |> Flow.add_edge({:m_outer, mt, false}, {:demand, :generic}, n, 0, {:outer_pay, mt})
          |> Flow.add_edge({:m_outer, mt, true}, {:demand, :generic}, n, 0, {:outer_pay, mt})
        end)

      {:S, n}, g when is_integer(n) and n > 0 ->
        add_snow_demand_edges(g, n)

      {mt, n}, g when mt in @mana_types and is_integer(n) and n > 0 ->
        g
        |> Flow.add_edge({:demand, mt}, :sink, n, 0)
        |> Flow.add_edge({:m_outer, mt, false}, {:demand, mt}, n, 0, {:outer_pay, mt})
        |> Flow.add_edge({:m_outer, mt, true}, {:demand, mt}, n, 0, {:outer_pay, mt})

      {{:hybrid, a, b} = hk, n}, g when is_integer(n) and n > 0 ->
        g
        |> Flow.add_edge({:demand, hk}, :sink, n, 0)
        |> Flow.add_edge({:m_outer, a, false}, {:demand, hk}, n, 0, {:outer_pay, a})
        |> Flow.add_edge({:m_outer, a, true}, {:demand, hk}, n, 0, {:outer_pay, a})
        |> Flow.add_edge({:m_outer, b, false}, {:demand, hk}, n, 0, {:outer_pay, b})
        |> Flow.add_edge({:m_outer, b, true}, {:demand, hk}, n, 0, {:outer_pay, b})

      _, g ->
        g
    end)
  end

  defp add_snow_demand_edges(graph, n) do
    g1 = Flow.add_edge(graph, {:demand, :S}, :sink, n, 0)

    Enum.reduce(@mana_types, g1, fn mt, acc ->
      Flow.add_edge(acc, {:m_outer, mt, true}, {:demand, :S}, n, 0, {:outer_pay, mt})
    end)
  end

  defp demand_sort_key({mt, _}) when mt in @mana_types, do: {0, Preme.ManaTypes.rank(mt)}

  defp demand_sort_key({{:hybrid, a, b}, _}),
    do: {1, {Preme.ManaTypes.rank(a), Preme.ManaTypes.rank(b)}}

  defp demand_sort_key({:S, _}), do: {2, 0}
  defp demand_sort_key({:generic, _}), do: {3, 0}
  defp demand_sort_key({other, _}), do: {4, other}

  defp add_pool_edges(graph, pool, build_ctx) do
    # Separate interchangeable units only for pricing. The engine uses
    # the explicit tag preferences to spend the chosen class (CR 106.6).
    {earned, unused} = build_ctx.spend_context[:bonus_counts] || {%{}, %{}}
    ordinary = if map_size(earned) > 0, do: @ordinary_unit_weight, else: 0

    pool
    |> ManaPool.unit_class_counts()
    |> Enum.flat_map(fn {key, count} ->
      bonus = Map.get(earned, key, 0)
      waste = Map.get(unused, key, 0)

      groups = [
        {bonus, 0, true},
        {count - bonus - waste, ordinary, false},
        {waste, @unused_bonus_weight, false}
      ]

      for {capacity, cost, matching?} <- groups,
          capacity > 0,
          do: {key, capacity, cost, matching?}
    end)
    |> Enum.with_index()
    |> Enum.reduce(graph, fn {{{type, restriction, snow?}, count, cost, matching?}, idx}, g ->
      node = {:pool, idx, type}
      g1 = Flow.add_edge(g, :source, node, count, cost)

      add_unit_destination_edges(
        g1,
        %{
          node: node,
          type: type,
          restriction: restriction,
          snow?: snow?,
          cap: count,
          out_cost: unit_spend_cost(type, restriction, snow?),
          meta: {:pool_unit, type, restriction, snow?, matching?}
        },
        build_ctx
      )
    end)
  end

  defp add_direct_edges(graph, directs, build_ctx) do
    Enum.reduce(directs, graph, fn src, g ->
      case src do
        %{kind: :single} -> add_single_source_edges(g, src, build_ctx)
        %{kind: :bundle} -> add_bundle_source_edges(g, src, build_ctx)
      end
    end)
  end

  defp add_single_source_edges(graph, %{oid: oid, outcomes: outcomes} = src, build_ctx) do
    node = {:single, oid}
    rank = Map.fetch!(build_ctx.oid_ranks, oid)
    flex = distinct_output_types_count(outcomes)

    supply_cost =
      permanent_base_cost(src) + flex * @flex_weight + @yield_weight + rank * @oid_weight

    g1 = Flow.add_edge(graph, :source, node, 1, supply_cost + build_ctx.made_mana_cost)

    # Emit strictly one cheapest deterministic edge per {destination, mana_type, snow?}
    # from `node`, keeping per-outcome tier, restriction, and unit spend costs.
    {best_by_key, rev_keys} =
      Enum.reduce(outcomes, {%{}, []}, fn outcome, acc ->
        [{{type, restriction, snow?}, 1}] = ManaPool.unit_class_counts(outcome.mana_added)

        out_cost =
          non_auto_outcome_tier(outcome) + outcome_unrestricted_cost(outcome) +
            unit_spend_cost(type, restriction, snow?)

        meta = {:single_outcome, oid, outcome, type, restriction, snow?}
        dests = unit_dest_candidates(type, restriction, snow?, out_cost, meta, build_ctx, nil)
        record_cheapest_dests(dests, {type, snow?}, acc)
      end)

    emit_dedup_edges(g1, node, best_by_key, Enum.reverse(rev_keys))
  end

  defp unit_dest_candidates(type, restriction, snow?, out_cost, meta, build_ctx, skip_filter_oid) do
    outer_dest =
      if unit_usable?(type, restriction, build_ctx.spend_context) do
        [{{:m_outer, type, snow?}, out_cost, meta}]
      else
        []
      end

    filter_in_penalty = if tagged_outcome?(meta), do: @tagged_filter_weight, else: 0

    filter_dests =
      for f <- build_ctx.filters,
          f.oid != skip_filter_oid,
          not f.requires_snow_input? or snow?,
          MapSet.member?(f.accepted_types, type),
          unit_usable?(type, restriction, f.spend_context) do
        {f.in_node, out_cost + filter_in_penalty, {:to_filter, meta, type, restriction, snow?}}
      end

    outer_dest ++ filter_dests
  end

  defp record_cheapest_dests(dests, class_key, acc) do
    Enum.reduce(dests, acc, fn {dest, edge_cost, edge_meta}, {best_map, rev_keys} ->
      key = {dest, class_key}

      case Map.fetch(best_map, key) do
        {:ok, {prev_cost, _prev_meta}} when prev_cost <= edge_cost ->
          {best_map, rev_keys}

        {:ok, _} ->
          {Map.put(best_map, key, {edge_cost, edge_meta}), rev_keys}

        :error ->
          {Map.put(best_map, key, {edge_cost, edge_meta}), [key | rev_keys]}
      end
    end)
  end

  defp emit_dedup_edges(graph, from_node, best_by_key, keys) do
    Enum.reduce(keys, graph, fn {dest, _class_key} = key, g ->
      {edge_cost, edge_meta} = Map.fetch!(best_by_key, key)
      Flow.add_edge(g, from_node, dest, 1, edge_cost, edge_meta)
    end)
  end

  defp add_bundle_source_edges(graph, %{oid: oid, outcome: outcome} = src, build_ctx) do
    groups = ManaPool.unit_class_counts(outcome.mana_added)

    supply_cost =
      case build_ctx.bundle_cost_mode do
        :fixed_external -> 0
        :per_unit -> bundle_fixed_cost(src, build_ctx.oid_ranks)
      end

    groups
    |> Enum.with_index()
    |> Enum.reduce(graph, fn {{{type, restriction, snow?}, count}, g_idx}, g ->
      node = {:bundle, oid, g_idx}
      g1 = Flow.add_edge(g, :source, node, count, supply_cost + build_ctx.made_mana_cost)

      Enum.reduce(Map.get(outcome, :independent_colors, [type]), g1, fn type, graph ->
        out_cost = unit_spend_cost(type, restriction, snow?)
        meta = {:bundle_outcome, oid, outcome, type, restriction, snow?}

        add_unit_destination_edges(
          graph,
          %{
            node: node,
            type: type,
            restriction: restriction,
            snow?: snow?,
            cap: count,
            out_cost: out_cost,
            meta: meta
          },
          build_ctx
        )
      end)
    end)
  end

  defp add_filter_edges(graph, filter_infos, build_ctx) do
    Enum.reduce(filter_infos, graph, fn f, g ->
      flex = distinct_output_types_count(f.source.outcomes)

      filter_cost =
        @tier_filter + flex * @flex_weight + @yield_weight + f.rank * @oid_weight

      g1 = Flow.add_edge(g, f.in_node, f.out_node, 1, filter_cost, {:filter_use, f.oid})

      # Outgoing edges from F_out to M_outer and to other filters F_k_in (k != f.oid),
      # deduplicated strictly to one minimum-cost edge per {destination, mana_type, snow?}.
      {best_by_key, rev_keys} =
        Enum.reduce(f.source.outcomes, {%{}, []}, fn outcome, acc ->
          [{{type, restriction, snow?}, 1}] = ManaPool.unit_class_counts(outcome.mana_added)

          out_cost =
            non_auto_outcome_tier(outcome) + outcome_unrestricted_cost(outcome) +
              unit_spend_cost(type, restriction, snow?)

          meta = {:filter_outcome, f.oid, outcome, type, restriction, snow?}
          dests = unit_dest_candidates(type, restriction, snow?, out_cost, meta, build_ctx, f.oid)
          record_cheapest_dests(dests, {type, snow?}, acc)
        end)

      emit_dedup_edges(g1, f.out_node, best_by_key, Enum.reverse(rev_keys))
    end)
  end

  defp add_unit_destination_edges(graph, unit, build_ctx) do
    g1 =
      if unit_usable?(unit.type, unit.restriction, build_ctx.spend_context) do
        Flow.add_edge(
          graph,
          unit.node,
          {:m_outer, unit.type, unit.snow?},
          unit.cap,
          unit.out_cost,
          unit.meta
        )
      else
        graph
      end

    filter_in_cost = unit_filter_in_cost(unit.out_cost, unit.meta)

    Enum.reduce(build_ctx.filters, g1, fn f, acc ->
      maybe_add_unit_filter_edge(acc, unit, f, filter_in_cost)
    end)
  end

  defp maybe_add_unit_filter_edge(graph, unit, f, filter_in_cost) do
    if (not f.requires_snow_input? or unit.snow?) and
         MapSet.member?(f.accepted_types, unit.type) and
         unit_usable?(unit.type, unit.restriction, f.spend_context) do
      Flow.add_edge(
        graph,
        unit.node,
        f.in_node,
        unit.cap,
        filter_in_cost,
        {:to_filter, unit.meta, unit.type, unit.restriction, unit.snow?}
      )
    else
      graph
    end
  end

  defp unit_filter_in_cost(out_cost, meta) do
    if tagged_outcome?(meta), do: out_cost + @tagged_filter_weight, else: out_cost
  end

  defp tagged_outcome?({_kind, _oid, %{mana_added: pool}, _mt, _restr, _snow?}) do
    ManaPool.tags(pool) != []
  end

  defp tagged_outcome?({:pool_unit, _, _, _, matching?}), do: matching?
  defp tagged_outcome?(_meta), do: false

  # --- Cost Helpers ---

  defp permanent_base_cost(%{creature?: true}), do: @tier_creature
  defp permanent_base_cost(%{land?: true}), do: @tier_land
  defp permanent_base_cost(_src), do: @tier_artifact

  defp bundle_fixed_cost(%{oid: oid, outcome: outcome} = src, oid_ranks) do
    rank = Map.fetch!(oid_ranks, oid)
    flex = bundle_flex(src)

    permanent_base_cost(src) +
      non_auto_outcome_tier(outcome) +
      outcome_unrestricted_cost(outcome) +
      flex * @flex_weight +
      outcome.total_yield * @yield_weight +
      rank * @oid_weight
  end

  defp bundle_flex(%{outcome: %{independent_colors: colors}}), do: length(colors)
  defp bundle_flex(%{flex: flex}) when is_integer(flex), do: flex

  defp bundle_flex(%{outcome: %{mana_added: mana_added}}) do
    mana_added
    |> ManaPool.restriction_counts()
    |> Enum.map(fn {{t, _r}, _c} -> t end)
    |> Enum.uniq()
    |> length()
  end

  defp outcome_unrestricted_cost(outcome) do
    groups = ManaPool.restriction_counts(outcome.mana_added)

    if groups != [] and Enum.all?(groups, fn {{_t, r}, _c} -> not is_nil(r) end) do
      0
    else
      @unrestricted_weight
    end
  end

  defp non_auto_outcome_tier(%{leaves_self?: true}), do: @tier_sacrifice
  defp non_auto_outcome_tier(%{removes_self_counters?: true}), do: @tier_counter
  defp non_auto_outcome_tier(_outcome), do: 0

  defp unit_spend_cost(:C, nil, false), do: @unit_unrestricted_colorless_nonsnow
  defp unit_spend_cost(:C, nil, true), do: @unit_unrestricted_colorless_snow
  defp unit_spend_cost(_type, nil, false), do: @unit_unrestricted_colored_nonsnow
  defp unit_spend_cost(_type, nil, true), do: @unit_unrestricted_colored_snow
  defp unit_spend_cost(:C, _restriction, false), do: @unit_restricted_colorless_nonsnow
  defp unit_spend_cost(:C, _restriction, true), do: @unit_restricted_colorless_snow
  defp unit_spend_cost(_type, _restriction, false), do: @unit_restricted_colored_nonsnow
  defp unit_spend_cost(_type, _restriction, true), do: @unit_restricted_colored_snow

  defp distinct_output_types_count(outcomes) do
    outcomes
    |> Enum.flat_map(fn o ->
      o.mana_added |> ManaPool.restriction_counts() |> Enum.map(fn {{t, _r}, _c} -> t end)
    end)
    |> Enum.uniq()
    |> length()
  end

  defp accepted_filter_input_types(outcomes) do
    Enum.reduce(outcomes, MapSet.new(), fn %{mana_cost: mc}, acc ->
      Enum.reduce(mc || %{}, acc, fn
        {:generic, n}, s when is_integer(n) and n > 0 ->
          MapSet.union(s, MapSet.new(@mana_types))

        {:S, n}, s when is_integer(n) and n > 0 ->
          MapSet.union(s, MapSet.new(@mana_types))

        {mt, n}, s when mt in @mana_types and is_integer(n) and n > 0 ->
          MapSet.put(s, mt)

        {{:hybrid, a, b}, n}, s when is_integer(n) and n > 0 ->
          s |> MapSet.put(a) |> MapSet.put(b)

        _, s ->
          s
      end)
    end)
  end

  defp filter_requires_snow_input?(outcomes) do
    outcomes != [] and
      Enum.all?(outcomes, fn %{mana_cost: mc} ->
        Map.get(mc || %{}, :S, 0) > 0
      end)
  end

  defp unit_usable?(_type, nil, _ctx), do: true

  defp unit_usable?(_type, restriction, ctx) do
    ManaPool.restriction_allows?(restriction, ctx)
  end

  # --- Plan Extraction (Filter-First Topological Ordering) ---

  defp extract_plan_from_edges(pos_edges, build_ctx) do
    allocation = extract_outer_allocation(pos_edges)
    unit_allocation = extract_outer_unit_allocation(pos_edges)

    active_filter_oids =
      for %{meta: {:filter_use, f_oid}} <- pos_edges, into: MapSet.new(), do: f_oid

    {direct_steps, direct_to_filter_deps, direct_feeds_filter} =
      extract_direct_steps(pos_edges)

    direct_steps = fill_color_choices(direct_steps, pos_edges, build_ctx)

    case extract_filter_steps(pos_edges, active_filter_oids, build_ctx) do
      {:ok, filter_steps, filter_to_filter_deps} ->
        order_extracted_steps(
          direct_steps,
          filter_steps,
          direct_to_filter_deps ++ filter_to_filter_deps,
          direct_feeds_filter,
          allocation,
          unit_allocation
        )

      :error ->
        :infeasible
    end
  end

  defp extract_outer_allocation(pos_edges) do
    Enum.reduce(pos_edges, %{}, fn
      %{flow: flow, meta: {:outer_pay, mt}}, acc when flow > 0 ->
        Map.update(acc, mt, flow, &(&1 + flow))

      _, acc ->
        acc
    end)
  end

  defp extract_outer_unit_allocation(pos_edges) do
    Enum.reduce(pos_edges, %{}, fn edge, acc ->
      case edge do
        %{to: {:m_outer, mt, snow?}, flow: flow, meta: {:pool_unit, mt, restr, snow?, _}}
        when flow > 0 ->
          Map.update(acc, {mt, restr, snow?}, flow, &(&1 + flow))

        %{to: {:m_outer, mt, snow?}, flow: flow, meta: {:single_outcome, _, _, mt, restr, snow?}}
        when flow > 0 ->
          Map.update(acc, {mt, restr, snow?}, flow, &(&1 + flow))

        %{to: {:m_outer, mt, snow?}, flow: flow, meta: {:bundle_outcome, _, _, mt, restr, snow?}}
        when flow > 0 ->
          Map.update(acc, {mt, restr, snow?}, flow, &(&1 + flow))

        %{to: {:m_outer, mt, snow?}, flow: flow, meta: {:filter_outcome, _, _, mt, restr, snow?}}
        when flow > 0 ->
          Map.update(acc, {mt, restr, snow?}, flow, &(&1 + flow))

        _ ->
          acc
      end
    end)
  end

  defp fill_color_choices(steps, edges, ctx) do
    Map.new(steps, fn {oid, step} ->
      case ctx.directs_by_oid[oid] do
        %{outcome: %{independent_colors: [default | _], total_yield: count, ab_id: ab}} ->
          used = Enum.flat_map(edges, &colors_used(&1, oid))
          colors = used ++ List.duplicate(default, count - length(used))
          {oid, %{step | activation: {oid, ab, colors}}}

        _ ->
          {oid, step}
      end
    end)
  end

  defp colors_used(%{meta: {:bundle_outcome, id, _, type, _, _}, flow: n}, id),
    do: List.duplicate(type, n)

  defp colors_used(
         %{meta: {:to_filter, {:bundle_outcome, id, _, type, _, _}, _, _, _}, flow: n},
         id
       ),
       do: List.duplicate(type, n)

  defp colors_used(_, _), do: []

  defp extract_direct_steps(pos_edges) do
    Enum.reduce(pos_edges, {%{}, [], MapSet.new()}, fn edge, {steps, deps, feeds_f} ->
      case edge.meta do
        {:single_outcome, oid, outcome, _mt, _r, _s} ->
          step = build_direct_step(oid, outcome)
          {Map.put_new(steps, oid, step), deps, feeds_f}

        {:bundle_outcome, oid, outcome, _mt, _r, _s} ->
          step = build_direct_step(oid, outcome)
          {Map.put_new(steps, oid, step), deps, feeds_f}

        {:to_filter, {:single_outcome, oid, outcome, _mt, _r, _s}, _in_type, _in_r, _in_s} ->
          {:filter_in, f_oid} = edge.to
          step = build_direct_step(oid, outcome)
          {Map.put_new(steps, oid, step), [{oid, f_oid} | deps], MapSet.put(feeds_f, oid)}

        {:to_filter, {:bundle_outcome, oid, outcome, _mt, _r, _s}, _in_type, _in_r, _in_s} ->
          {:filter_in, f_oid} = edge.to
          step = build_direct_step(oid, outcome)
          {Map.put_new(steps, oid, step), [{oid, f_oid} | deps], MapSet.put(feeds_f, oid)}

        _ ->
          {steps, deps, feeds_f}
      end
    end)
  end

  defp build_direct_step(oid, outcome) do
    detail = maybe_put(%{}, :hybrid_choice, outcome.hybrid_choice)

    %{
      oid: oid,
      activation: {oid, outcome.ab_id, outcome.chosen_mana},
      detail: detail
    }
  end

  defp extract_filter_steps(pos_edges, active_filter_oids, build_ctx) do
    incoming_by_filter =
      Enum.reduce(pos_edges, %{}, fn
        %{to: {:filter_in, f_oid}, meta: {:to_filter, upstream_meta, in_type, in_restr, in_snow?}},
        acc ->
          Map.put(acc, f_oid, {upstream_meta, in_type, in_restr, in_snow?})

        _, acc ->
          acc
      end)

    outgoing_by_filter =
      Enum.reduce(pos_edges, %{}, fn
        %{from: {:filter_out, f_oid}, meta: {:filter_outcome, f_oid, outcome, _mt, _r, _s}},
        acc ->
          Map.put(acc, f_oid, outcome)

        %{
          from: {:filter_out, f_oid},
          meta: {:to_filter, {:filter_outcome, f_oid, outcome, _mt, _r, _s}, _, _, _}
        },
        acc ->
          Map.put(acc, f_oid, outcome)

        _, acc ->
          acc
      end)

    Enum.reduce_while(active_filter_oids, {:ok, %{}, []}, fn f_oid, {:ok, steps, deps} ->
      build_filter_step(f_oid, incoming_by_filter, outgoing_by_filter, build_ctx, steps, deps)
    end)
  end

  defp build_filter_step(f_oid, incoming_by_filter, outgoing_by_filter, build_ctx, steps, deps) do
    with {:ok, {upstream_meta, in_type, in_restr, in_snow?}} <-
           Map.fetch(incoming_by_filter, f_oid),
         {:ok, out_outcome} <- Map.fetch(outgoing_by_filter, f_oid),
         {:ok, matched_outcome} <-
           match_filter_outcome(f_oid, in_type, in_snow?, out_outcome, build_ctx) do
      detail =
        %{inner_pay: %{{in_type, in_restr, in_snow?} => 1}, inner_tags: []}
        |> maybe_put(:hybrid_choice, matched_outcome.hybrid_choice)

      step = %{
        oid: f_oid,
        activation: {f_oid, matched_outcome.ab_id, matched_outcome.chosen_mana},
        detail: detail
      }

      next_deps =
        case upstream_meta do
          {:filter_outcome, prev_f_oid, _, _, _, _} -> [{prev_f_oid, f_oid} | deps]
          _ -> deps
        end

      {:cont, {:ok, Map.put(steps, f_oid, step), next_deps}}
    else
      _ -> {:halt, :error}
    end
  end

  defp match_filter_outcome(f_oid, in_type, in_snow?, out_outcome, build_ctx) do
    %{source: %{outcomes: outcomes}} = Map.fetch!(build_ctx.filters_by_oid, f_oid)

    found =
      Enum.find(outcomes, fn o ->
        o.ab_id == out_outcome.ab_id and
          o.chosen_mana == out_outcome.chosen_mana and
          outcome_accepts_input?(o.mana_cost, in_type, in_snow?)
      end) || out_outcome

    {:ok, found}
  end

  defp outcome_accepts_input?(%{S: n}, _in_type, in_snow?) when is_integer(n) and n > 0,
    do: in_snow?

  defp outcome_accepts_input?(%{generic: n}, _in_type, _in_snow?) when is_integer(n) and n > 0,
    do: true

  defp outcome_accepts_input?(mc, in_type, _in_snow?) when is_map(mc) do
    Map.get(mc, in_type, 0) > 0 or
      Enum.any?(mc, fn
        {{:hybrid, a, b}, n} when is_integer(n) and n > 0 -> in_type == a or in_type == b
        _ -> false
      end)
  end

  defp outcome_accepts_input?(_, _, _), do: false

  # Filter-first ordering: execute filter feeders and active filters in
  # topological order BEFORE direct sources that feed only `M_outer`, so filter
  # chains receive their inputs in producer-before-consumer order without
  # competing with later outer-only pool additions.
  defp order_extracted_steps(
         direct_steps,
         filter_steps,
         deps,
         direct_feeds_filter,
         allocation,
         unit_allocation
       ) do
    phase1_map =
      direct_steps
      |> Enum.filter(fn {oid, _} -> MapSet.member?(direct_feeds_filter, oid) end)
      |> Map.new()
      |> Map.merge(filter_steps)

    phase2_steps =
      direct_steps
      |> Enum.reject(fn {oid, _} -> MapSet.member?(direct_feeds_filter, oid) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    case topo_sort_oids(Map.keys(phase1_map), deps) do
      {:ok, ordered_oids} ->
        phase1_steps = Enum.map(ordered_oids, &Map.fetch!(phase1_map, &1))
        all_steps = phase1_steps ++ phase2_steps

        {:ok,
         %{
           activations: Enum.map(all_steps, & &1.activation),
           allocation: allocation,
           unit_allocation: unit_allocation,
           step_details: Enum.map(all_steps, & &1.detail)
         }}

      :cycle ->
        :infeasible
    end
  end

  defp topo_sort_oids([], _deps), do: {:ok, []}

  defp topo_sort_oids(oids, deps) do
    oid_set = MapSet.new(oids)

    valid_deps =
      deps
      |> Enum.uniq()
      |> Enum.filter(fn {u, v} ->
        u != v and MapSet.member?(oid_set, u) and MapSet.member?(oid_set, v)
      end)

    in_deg =
      Enum.reduce(valid_deps, Map.new(oids, &{&1, 0}), fn {_u, v}, acc ->
        Map.update!(acc, v, &(&1 + 1))
      end)

    adj =
      Enum.reduce(valid_deps, %{}, fn {u, v}, acc ->
        Map.update(acc, u, [v], &[v | &1])
      end)

    ready =
      in_deg
      |> Enum.filter(fn {_oid, deg} -> deg == 0 end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    kahn_loop(ready, in_deg, adj, [], length(oids))
  end

  defp kahn_loop([], _in_deg, _adj, acc, expected) do
    if length(acc) == expected, do: {:ok, Enum.reverse(acc)}, else: :cycle
  end

  defp kahn_loop([u | rest], in_deg, adj, acc, expected) do
    neighbors = Map.get(adj, u, [])

    {next_in_deg, newly_ready} =
      Enum.reduce(neighbors, {in_deg, []}, fn v, {deg_map, r_acc} ->
        new_deg = Map.fetch!(deg_map, v) - 1
        next_map = Map.put(deg_map, v, new_deg)
        next_r = if new_deg == 0, do: [v | r_acc], else: r_acc
        {next_map, next_r}
      end)

    next_ready = Enum.sort(rest ++ newly_ready)
    kahn_loop(next_ready, next_in_deg, adj, [u | acc], expected)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
