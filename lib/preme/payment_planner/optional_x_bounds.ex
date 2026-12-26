defmodule Preme.PaymentPlanner.OptionalXBounds do
  @moduledoc false

  alias Preme.GameState
  alias Preme.Layers
  alias Preme.PaymentPlanner
  alias Preme.Prompt
  alias Preme.Prompt.PaymentSpec

  @default_x_span 12
  @default_total_budget 1024
  @per_value_search_budget 128
  @valid_policies [:auto, :lands_only, :all_sources]
  @default_policies [:auto, :all_sources]
  @allowed_opts [
    :prompt_id,
    :policies,
    :min,
    :max,
    :manland_exclude_oid,
    :source_filter,
    :budget
  ]
  @known_cost_keys [:W, :U, :B, :R, :G, :C, :S, :generic]
  @mana_colors [:W, :U, :B, :R, :G]

  @doc false
  def default_span, do: @default_x_span

  @doc false
  def default_budget, do: @default_total_budget

  @doc false
  def query(%GameState{status: :finished}, _player_id, _opts), do: {:error, :game_finished}

  def query(%GameState{} = state, player_id, opts) do
    with :ok <- validate_options(opts),
         {:ok, requested_policies} <- validate_policies(opts),
         {:ok, budget} <- validate_budget(opts),
         {:ok, exclusions} <- PaymentSpec.exclusion_opts(opts, :query),
         {:ok, prompt} <-
           PaymentSpec.validate_prompt_context(state, player_id, Keyword.take(opts, [:prompt_id])),
         {:ok, %{mana_cost: raw_mana}} <- PaymentSpec.optional_x_prompt_info(prompt),
         {:ok, bounds} <- validate_bounds(prompt, opts) do
      {:ok,
       run_query(
         state,
         player_id,
         prompt,
         raw_mana,
         bounds,
         requested_policies,
         exclusions,
         budget
       )}
    end
  end

  # --- Input validation ---

  defp validate_options(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_opts)) do
        nil -> :ok
        unknown -> {:error, {:unknown_option, unknown}}
      end
    else
      {:error, :invalid_options}
    end
  end

  defp validate_policies(opts) do
    policies = Keyword.get(opts, :policies, @default_policies)

    if is_list(policies) and policies != [] and Enum.all?(policies, &(&1 in @valid_policies)) do
      {:ok, Enum.uniq(policies)}
    else
      {:error, :invalid_source_policy}
    end
  end

  defp validate_budget(opts) do
    budget = Keyword.get(opts, :budget, @default_total_budget)

    if is_integer(budget) and budget > 0 do
      {:ok, budget}
    else
      {:error, :invalid_budget}
    end
  end

  defp validate_bounds(%Prompt{options: prompt_opts}, opts) do
    prompt_opts = prompt_opts || %{}
    raw_min = normalize_prompt_min(Map.get(prompt_opts, :min))
    zero_distinct? = Map.get(prompt_opts, :zero_distinct_from_decline?, true) == true
    prompt_min = if raw_min == 0 and not zero_distinct?, do: 1, else: raw_min
    prompt_max = normalize_prompt_max(Map.get(prompt_opts, :max))
    exhausted_prompt? = is_integer(prompt_max) and prompt_max < prompt_min

    has_min? = Keyword.has_key?(opts, :min)
    has_max? = Keyword.has_key?(opts, :max)
    raw_min_opt = Keyword.get(opts, :min, prompt_min)
    raw_max_opt = Keyword.get(opts, :max)

    cond do
      has_min? and (not is_integer(raw_min_opt) or raw_min_opt < 0 or raw_min_opt < prompt_min) ->
        {:error, :invalid_bounds}

      has_min? and is_integer(prompt_max) and not exhausted_prompt? and raw_min_opt > prompt_max ->
        {:error, :invalid_bounds}

      has_max? and (not is_integer(raw_max_opt) or raw_max_opt < 0 or raw_max_opt < raw_min_opt) ->
        {:error, :invalid_bounds}

      exhausted_prompt? ->
        {:ok,
         %{
           prompt_min: prompt_min,
           prompt_max: prompt_max,
           window_min: raw_min_opt,
           window_max: nil,
           zero_distinct?: zero_distinct?,
           zero_allowed?: false
         }}

      true ->
        requested_max = if has_max?, do: raw_max_opt, else: raw_min_opt + @default_x_span

        window_max =
          if is_integer(prompt_max), do: min(requested_max, prompt_max), else: requested_max

        zero_allowed? =
          prompt_min == 0 and zero_distinct? and (is_nil(prompt_max) or prompt_max >= 0)

        {:ok,
         %{
           prompt_min: prompt_min,
           prompt_max: prompt_max,
           window_min: raw_min_opt,
           window_max: window_max,
           zero_distinct?: zero_distinct?,
           zero_allowed?: zero_allowed?
         }}
    end
  end

  defp normalize_prompt_min(n) when is_integer(n) and n >= 0, do: n
  defp normalize_prompt_min(_), do: 0

  defp normalize_prompt_max(n) when is_integer(n), do: n
  defp normalize_prompt_max(_), do: nil

  # --- Shared snapshot, shared filtered probes, and per-policy bounded evaluation ---

  defp run_query(
         state,
         player_id,
         prompt,
         raw_mana,
         bounds,
         requested_policies,
         exclusions,
         budget
       ) do
    snapshot = Layers.evaluate_snapshot(state)

    {:ok, base_spec} =
      PaymentSpec.from_state(state, player_id,
        snapshot: snapshot,
        require_optional_x?: true,
        x_value: 0,
        prompt_id: prompt.id
      )

    probes =
      PaymentPlanner.probe_sources(
        state,
        player_id,
        [{:snapshot, snapshot} | exclusions.filter_opts]
      )

    ctx = %{
      state: state,
      player_id: player_id,
      prompt: prompt,
      raw_mana: raw_mana,
      bounds: bounds,
      snapshot: snapshot,
      base_spec: base_spec,
      probes: probes,
      filter_opts: exclusions.filter_opts
    }

    {policies_map, remaining} =
      Enum.reduce(requested_policies, {%{}, budget}, fn policy, {acc, rem} ->
        {policy_bounds, next_rem} = evaluate_policy(ctx, policy, rem)
        {Map.put(acc, policy, policy_bounds), next_rem}
      end)

    proven_impossible? = match?(%{all_sources: %{proven_impossible?: true}}, policies_map)
    budget_exhausted? = Enum.any?(Map.values(policies_map), & &1.budget_exhausted?)

    %{
      prompt_id: prompt.id,
      kind: :pay_optional_cost,
      stage: :payment,
      zero_distinct_from_decline?: bounds.zero_distinct?,
      zero_allowed?: bounds.zero_allowed?,
      prompt_min: bounds.prompt_min,
      prompt_max: bounds.prompt_max,
      window_min: bounds.window_min,
      window_max: bounds.window_max,
      excluded_object_id: exclusions.excluded_oid,
      source_filter_applied?: exclusions.filter_applied?,
      requested_policies: requested_policies,
      policies: policies_map,
      proven_impossible?: proven_impossible?,
      budget_exhausted?: budget_exhausted?,
      work_used: budget - remaining
    }
  end

  defp evaluate_policy(ctx, policy, budget_rem) do
    bounds = ctx.bounds

    {upper_bound, upper_bound_proof} =
      prove_upper_bound(
        ctx.state,
        ctx.player_id,
        ctx.raw_mana,
        ctx.base_spec,
        bounds.prompt_max,
        policy,
        ctx.probes,
        ctx.filter_opts
      )

    {probed, next_rem, stopped_by_budget?} =
      probe_policy_window(ctx, policy, upper_bound, budget_rem)

    verdicts = Map.new(probed)
    reachable = for {n, :reachable} <- probed, do: n
    unreachable = for {n, :unreachable} <- probed, do: n
    unknown = for {n, {:unknown, _}} <- probed, do: n

    unknown_reasons =
      probed
      |> Enum.flat_map(fn
        {_n, {:unknown, reason}} -> [reason]
        _ -> []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    examined_min = if probed == [], do: nil, else: elem(hd(probed), 0)
    examined_max = if probed == [], do: nil, else: elem(List.last(probed), 0)

    # Compact O(1) witness for the closed upper tail: every integer >= this
    # threshold is provably unreachable by `upper_bound_proof` without
    # materializing unbounded verdict entries across large caller-supplied `:max`.
    proven_unreachable_from =
      if is_integer(upper_bound), do: max(bounds.prompt_min, upper_bound + 1), else: nil

    unexamined_below? =
      bounds.window_min > bounds.prompt_min and
        (is_nil(upper_bound) or upper_bound >= bounds.prompt_min)

    unexamined_above? =
      case {upper_bound, examined_max} do
        {nil, _} -> true
        {ub, nil} -> ub >= bounds.window_min
        {ub, emax} -> ub > emax
      end

    highest_witnessed = List.last(reachable)

    exact_max? =
      not is_nil(highest_witnessed) and
        not unexamined_above? and
        not Enum.any?(unknown, &(&1 > highest_witnessed))

    complete? = unknown == [] and not unexamined_below? and not unexamined_above?
    proven_impossible? = complete? and reachable == []

    policy_bounds = %{
      policy: policy,
      examined_min: examined_min,
      examined_max: examined_max,
      verdicts: verdicts,
      reachable_values: reachable,
      unreachable_values: unreachable,
      unknown_values: unknown,
      unknown_reasons: unknown_reasons,
      upper_bound: upper_bound,
      upper_bound_proof: upper_bound_proof,
      proven_unreachable_from: proven_unreachable_from,
      highest_witnessed: highest_witnessed,
      exact_max: if(exact_max?, do: highest_witnessed, else: nil),
      exact_max?: exact_max?,
      proven_impossible?: proven_impossible?,
      unexamined_below?: unexamined_below?,
      unexamined_above?: unexamined_above?,
      complete?: complete?,
      budget_exhausted?: stopped_by_budget?,
      work_used: budget_rem - next_rem
    }

    {policy_bounds, next_rem}
  end

  defp probe_policy_window(%{bounds: %{window_max: nil}}, _policy, _upper_bound, budget_rem) do
    {[], budget_rem, false}
  end

  defp probe_policy_window(ctx, policy, upper_bound, budget_rem) do
    lo = ctx.bounds.window_min
    hi = ctx.bounds.window_max
    probe_hi = if is_integer(upper_bound), do: min(hi, upper_bound), else: hi

    {rev_probed, remaining, stopped?} =
      if probe_hi >= lo do
        base_opts =
          [
            require_optional_x?: true,
            prompt_id: ctx.prompt.id,
            sources: policy,
            snapshot: ctx.snapshot,
            probes: ctx.probes
          ] ++ ctx.filter_opts

        Enum.reduce_while(lo..probe_hi, {[], budget_rem, false}, fn x, {acc, rem, _stopped} ->
          if rem <= 0 do
            {:halt, {acc, 0, true}}
          else
            inner_budget = min(@per_value_search_budget, rem - 1)

            opts =
              base_opts
              |> Keyword.put(:x_value, x)
              |> Keyword.put(:search_budget, inner_budget)

            {verdict, rem_after} =
              case PaymentPlanner.feasibility_with_budget(ctx.state, ctx.player_id, opts) do
                {:ok, _probes, r} -> {:reachable, r}
                {{:error, {:unsure, reason}}, _probes, r} -> {{:unknown, reason}, r}
                {{:error, _reason}, _probes, r} -> {:unreachable, r}
              end

            search_used = max(inner_budget - rem_after, 0)
            next_rem = max(rem - 1 - search_used, 0)
            next_acc = [{x, verdict} | acc]

            if next_rem == 0 and (x < probe_hi or match?({:unknown, _}, verdict)) do
              {:halt, {next_acc, 0, true}}
            else
              {:cont, {next_acc, next_rem, false}}
            end
          end
        end)
      else
        {[], budget_rem, false}
      end

    {Enum.reverse(rev_probed), remaining, stopped?}
  end

  # --- Sound upper-bound proof (prompt bound and/or filtered mana-supply proof) ---

  defp prove_upper_bound(
         state,
         player_id,
         raw_mana,
         spec,
         prompt_max,
         policy,
         probes,
         filter_opts
       ) do
    payment_ub =
      case supply_payment_upper_bound(
             state,
             player_id,
             raw_mana,
             spec,
             policy,
             probes,
             filter_opts
           ) do
        {:ok, _} = ok ->
          ok

        :unknown ->
          exact_max_x_upper_bound(
            state,
            player_id,
            raw_mana,
            spec,
            prompt_max,
            policy,
            probes,
            filter_opts
          )
      end

    case {prompt_max, payment_ub} do
      {pm, {:ok, pub}} when is_integer(pm) and pub < pm ->
        {pub, :payment_bound}

      {pm, _} when is_integer(pm) ->
        {pm, :prompt_bound}

      {nil, {:ok, pub}} ->
        {pub, :payment_bound}

      {nil, :unknown} ->
        {nil, :unproven}
    end
  end

  defp supply_payment_upper_bound(state, player_id, raw_mana, spec, policy, probes, filter_opts) do
    with {:ok, step, fixed_min} <- mana_cost_x_lb(raw_mana),
         {:ok, supply_ub} <-
           PaymentPlanner.mana_supply_upper_bound(
             state,
             player_id,
             spec,
             policy,
             probes,
             filter_opts
           ) do
      available_for_step = supply_ub - fixed_min
      {:ok, if(available_for_step < 0, do: -1, else: div(available_for_step, step))}
    else
      _ -> :unknown
    end
  end

  defp exact_max_x_upper_bound(
         state,
         player_id,
         raw_mana,
         %{life_cost: 0} = spec,
         prompt_max,
         policy,
         probes,
         filter_opts
       ) do
    opts =
      [sources: policy, probes: probes, snapshot: spec.snapshot] ++
        if(is_integer(prompt_max), do: [max: prompt_max], else: []) ++
        filter_opts

    case PaymentPlanner.max_payable_x(state, player_id, raw_mana, opts) do
      {:ok, cap, %{exact?: true}} -> {:ok, cap}
      {:error, :cannot_pay} -> {:ok, -1}
      _ -> :unknown
    end
  end

  defp exact_max_x_upper_bound(_, _, _, _, _, _, _, _), do: :unknown

  defp mana_cost_x_lb(cost) when is_map(cost) do
    step = Map.get(cost, :X, 0)

    if is_integer(step) and step >= 1 do
      with {:ok, fixed} <- min_mana_units(Map.delete(cost, :X)) do
        {:ok, step, fixed}
      end
    else
      :unknown
    end
  end

  defp mana_cost_x_lb(_), do: :unknown

  # Sound minimum number of mana units required to pay a concrete/hybrid mana cost map
  # (CR 107.4e: `{2/c}` requires at least 1 mana unit). Unrecognized symbol keys return
  # `:unknown` so non-mana-payable symbols can never produce an unsound ceiling.
  defp min_mana_units(cost) when is_map(cost) do
    Enum.reduce_while(cost, {:ok, 0}, fn
      {_k, 0}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {k, v}, {:ok, acc} when is_integer(v) and v > 0 ->
        if known_unit_cost_key?(k), do: {:cont, {:ok, acc + v}}, else: {:halt, :unknown}

      _, _ ->
        {:halt, :unknown}
    end)
  end

  defp known_unit_cost_key?(k) when k in @known_cost_keys, do: true

  defp known_unit_cost_key?({:hybrid, a, b}) when a in @mana_colors and b in @mana_colors,
    do: true

  defp known_unit_cost_key?({:hybrid_2, c}) when c in @mana_colors, do: true
  defp known_unit_cost_key?(_), do: false
end
