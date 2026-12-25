defmodule Preme.LegalActions.ChoiceBounds do
  @moduledoc false

  alias Preme.Engine
  alias Preme.GameState
  alias Preme.Layers
  alias Preme.LegalActions
  alias Preme.ManaCost
  alias Preme.PaymentPlanner
  alias Preme.Player
  alias Preme.Prompt
  alias Preme.Prompt.ActionFacts
  alias Preme.Prompt.PaymentSpec
  alias Preme.Prompt.StackContext

  @default_x_span 12
  @default_squad_span 8
  @default_total_budget 1024
  @per_value_budget 96
  @supported_kinds [:choose_x, :choose_squad]
  @valid_sources [:all_sources, :auto, :lands_only]
  @allowed_opts [:min, :max, :sources, :prompt_id, :budget, :card_store, :valid_card_names]
  @known_cost_keys [:W, :U, :B, :R, :G, :C, :S, :generic]
  @known_reduction_keys [:W, :U, :B, :R, :G, :C, :S, :generic]
  @mana_colors [:W, :U, :B, :R, :G]

  @doc false
  def default_span(:choose_x), do: @default_x_span
  def default_span(:choose_squad), do: @default_squad_span

  @doc false
  def default_budget, do: @default_total_budget

  @doc false
  def query(%GameState{status: :finished}, _player_id, _opts), do: {:error, :game_finished}

  def query(%GameState{} = state, player_id, opts) do
    with :ok <- validate_options(opts),
         :ok <- validate_actor(state, player_id),
         {:ok, prompt} <- validate_prompt(state, player_id, opts),
         {:ok, sources} <- validate_sources(opts),
         {:ok, budget} <- validate_budget(opts),
         {:ok, bounds} <- validate_bounds(prompt, opts) do
      handle_opts = Keyword.take(opts, [:card_store, :valid_card_names])
      {:ok, run_query(state, player_id, prompt, bounds, sources, budget, handle_opts)}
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

  defp validate_actor(state, player_id) do
    with {:ok, %Player{lost?: lost?}} <- GameState.fetch_player(state, player_id) do
      if lost?, do: {:error, :player_lost}, else: :ok
    end
  end

  defp validate_prompt(%GameState{pending_prompt: nil}, _player_id, _opts) do
    {:error, :no_pending_prompt}
  end

  defp validate_prompt(
         %GameState{pending_prompt: %Prompt{player_id: expected}},
         player_id,
         _opts
       )
       when expected != player_id do
    {:error, :wrong_prompt_player}
  end

  defp validate_prompt(%GameState{pending_prompt: %Prompt{} = prompt}, _player_id, opts) do
    with :ok <- validate_prompt_id(prompt, Keyword.get(opts, :prompt_id)) do
      if prompt.kind in @supported_kinds do
        {:ok, prompt}
      else
        {:error, :unsupported_prompt_kind}
      end
    end
  end

  defp validate_prompt_id(_prompt, nil), do: :ok

  defp validate_prompt_id(%Prompt{id: id}, expected) when is_integer(expected) and expected > 0 do
    if id == expected, do: :ok, else: {:error, :prompt_id_mismatch}
  end

  defp validate_prompt_id(_prompt, _bad), do: {:error, :invalid_prompt_id}

  defp validate_sources(opts) do
    sources = Keyword.get(opts, :sources, :all_sources)
    if sources in @valid_sources, do: {:ok, sources}, else: {:error, :invalid_source_policy}
  end

  defp validate_budget(opts) do
    budget = Keyword.get(opts, :budget, @default_total_budget)

    if is_integer(budget) and budget > 0 do
      {:ok, budget}
    else
      {:error, :invalid_budget}
    end
  end

  defp validate_bounds(%Prompt{kind: kind, options: prompt_opts}, opts) do
    prompt_opts = prompt_opts || %{}
    prompt_min = normalize_prompt_min(Map.get(prompt_opts, :min))
    prompt_max = normalize_prompt_max(Map.get(prompt_opts, :max))
    has_min? = Keyword.has_key?(opts, :min)
    has_max? = Keyword.has_key?(opts, :max)
    raw_min = Keyword.get(opts, :min, prompt_min)
    raw_max = Keyword.get(opts, :max)
    exhausted_prompt? = is_integer(prompt_max) and prompt_max < prompt_min

    cond do
      has_min? and (not is_integer(raw_min) or raw_min < 0 or raw_min < prompt_min) ->
        {:error, :invalid_bounds}

      has_min? and is_integer(prompt_max) and not exhausted_prompt? and raw_min > prompt_max ->
        {:error, :invalid_bounds}

      has_max? and (not is_integer(raw_max) or raw_max < 0 or raw_max < raw_min) ->
        {:error, :invalid_bounds}

      exhausted_prompt? ->
        {:ok,
         %{
           prompt_min: prompt_min,
           prompt_max: prompt_max,
           window_min: raw_min,
           window_max: nil
         }}

      true ->
        requested_max = if has_max?, do: raw_max, else: raw_min + default_span(kind)

        window_max =
          if is_integer(prompt_max), do: min(requested_max, prompt_max), else: requested_max

        {:ok,
         %{
           prompt_min: prompt_min,
           prompt_max: prompt_max,
           window_min: raw_min,
           window_max: window_max
         }}
    end
  end

  defp normalize_prompt_min(n) when is_integer(n) and n >= 0, do: n
  defp normalize_prompt_min(_), do: 0

  defp normalize_prompt_max(n) when is_integer(n), do: n
  defp normalize_prompt_max(_), do: nil

  # --- Bounded engine probing & range closure ---

  defp run_query(state, player_id, prompt, bounds, sources, budget, handle_opts) do
    {probed, probes, work_used, stopped_by_budget?} =
      probe_window(state, player_id, prompt, bounds, sources, budget, handle_opts)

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

    {upper_bound, upper_bound_proof} =
      prove_upper_bound(state, player_id, prompt, bounds.prompt_max, sources, probes)

    unexamined_below? =
      bounds.window_min > bounds.prompt_min and
        (is_nil(upper_bound) or upper_bound >= bounds.prompt_min)

    unexamined_above? =
      case {upper_bound, examined_max} do
        {nil, _} -> true
        {ub, nil} -> ub >= bounds.prompt_min
        {ub, emax} -> ub > emax
      end

    highest_witnessed = List.last(reachable)

    exact_max? =
      not is_nil(highest_witnessed) and
        not unexamined_above? and
        not Enum.any?(unknown, &(&1 > highest_witnessed))

    complete? = unknown == [] and not unexamined_below? and not unexamined_above?
    proven_unique? = complete? and length(reachable) == 1
    proven_impossible? = complete? and reachable == []

    %{
      prompt_id: prompt.id,
      kind: prompt.kind,
      stage: :commit,
      sources: sources,
      prompt_min: bounds.prompt_min,
      prompt_max: bounds.prompt_max,
      window_min: bounds.window_min,
      window_max: bounds.window_max,
      examined_min: examined_min,
      examined_max: examined_max,
      verdicts: verdicts,
      reachable_values: reachable,
      unreachable_values: unreachable,
      unknown_values: unknown,
      unknown_reasons: unknown_reasons,
      upper_bound: upper_bound,
      upper_bound_proof: upper_bound_proof,
      highest_witnessed: highest_witnessed,
      exact_max: if(exact_max?, do: highest_witnessed, else: nil),
      exact_max?: exact_max?,
      proven_unique?: proven_unique?,
      unique_value: if(proven_unique?, do: hd(reachable), else: nil),
      proven_impossible?: proven_impossible?,
      unexamined_below?: unexamined_below?,
      unexamined_above?: unexamined_above?,
      complete?: complete?,
      budget_exhausted?: stopped_by_budget? or :budget in unknown_reasons,
      work_used: work_used
    }
  end

  defp probe_window(_state, _player_id, _prompt, %{window_max: nil}, _sources, _budget, _opts) do
    {[], nil, 0, false}
  end

  defp probe_window(
         state,
         player_id,
         prompt,
         %{window_min: lo, window_max: hi},
         sources,
         budget,
         handle_opts
       ) do
    outer_id = prompt.id - 1
    cancel_target = StackContext.action_id(prompt)

    {rev_probed, probes, remaining, stopped?} =
      Enum.reduce_while(lo..hi, {[], nil, budget, false}, fn n, {acc, cat, rem, _stopped} ->
        if rem <= 0 do
          {:halt, {acc, cat, 0, true}}
        else
          # Charge 1 work unit for the top-level Engine.handle_action transition and
          # cap inner continuation search at the smaller of per-value and total budgets.
          inner_budget = min(@per_value_budget, rem - 1)
          result = Engine.handle_action(state, player_id, {:respond, prompt.id, n}, handle_opts)

          {verdict, next_cat, inner_used} =
            LegalActions.probe_choice_transition(
              result,
              player_id,
              outer_id,
              cancel_target,
              sources,
              cat,
              inner_budget,
              handle_opts
            )

          next_rem = max(rem - 1 - inner_used, 0)
          next_acc = [{n, verdict} | acc]

          if next_rem == 0 and (n < hi or verdict == {:unknown, :budget}) do
            {:halt, {next_acc, next_cat, 0, true}}
          else
            {:cont, {next_acc, next_cat, next_rem, false}}
          end
        end
      end)

    {Enum.reverse(rev_probed), probes, budget - remaining, stopped?}
  end

  # --- Sound upper-bound proof (prompt bound and/or payment-capacity proof) ---

  defp prove_upper_bound(state, player_id, prompt, prompt_max, sources, probes) do
    payment_ub = prove_payment_upper_bound(state, player_id, prompt, sources, probes)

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

  defp prove_payment_upper_bound(state, player_id, prompt, sources, probes) do
    snapshot = Layers.evaluate_snapshot(state)

    with {:ok, step, fixed_min, max_reduction} <- cost_lower_bound(prompt, player_id, snapshot),
         spec = PaymentSpec.for_x(state, player_id, snapshot, []),
         {:ok, supply_ub} <-
           PaymentPlanner.mana_supply_upper_bound(state, player_id, spec, sources, probes) do
      available_for_step = supply_ub + max_reduction - fixed_min
      {:ok, if(available_for_step < 0, do: -1, else: div(available_for_step, step))}
    else
      _ -> :unknown
    end
  end

  defp cost_lower_bound(prompt, player_id, snapshot) do
    case ActionFacts.choice_payment(prompt) do
      {:spell_x, facts, _max} ->
        if ActionFacts.dynamic_x_cost?(prompt) do
          :unknown
        else
          spell_linear_cost_lb(facts, player_id, snapshot, :x)
        end

      {:spell_squad, facts, _max} ->
        if Enum.any?(facts.self_reductions, &references_x?/1) do
          :unknown
        else
          spell_linear_cost_lb(facts, player_id, snapshot, {:squad, facts.squad_cost})
        end

      {:activated_ability_x, facts, _max} ->
        with {:ok, step, fixed} <- mana_cost_x_lb(facts.mana_cost),
             {:ok, red} <- ability_reduction_ub(facts, player_id, snapshot.rules) do
          {:ok, step, fixed, red}
        else
          _ -> :unknown
        end

      {:mana_ability_x, facts, _max} ->
        with {:ok, step, fixed} <- mana_cost_x_lb(facts.mana_cost) do
          {:ok, step, fixed, 0}
        else
          _ -> :unknown
        end

      {:special_action_x, facts, _max} ->
        with {:ok, step, fixed} <- mana_cost_x_lb(facts.mana_cost) do
          {:ok, step, fixed, 0}
        else
          _ -> :unknown
        end

      :unknown ->
        :unknown
    end
  end

  defp spell_linear_cost_lb(facts, player_id, snapshot, mode) do
    base = facts.base_cost || %{}
    add = facts.additional_mana || %{}

    with {:ok, step, fixed} <- spell_step_and_fixed(base, add, mode),
         {:ok, base_red} <- reduction_map_ub(facts.base_cost_reduction),
         {:ok, ext_red} <- external_reduction_ub(snapshot.rules.cost_modifiers, player_id),
         {:ok, self_red} <- self_reduction_ub(facts.self_reductions) do
      {:ok, step, fixed, base_red + ext_red + self_red}
    else
      _ -> :unknown
    end
  end

  defp spell_step_and_fixed(base, add, :x) do
    step = Map.get(base, :X, 0) + Map.get(add, :X, 0)

    if is_integer(step) and step >= 1 do
      with {:ok, fixed_base} <- min_mana_units(Map.delete(base, :X)),
           {:ok, fixed_add} <- min_mana_units(Map.delete(add, :X)) do
        {:ok, step, fixed_base + fixed_add}
      end
    else
      :unknown
    end
  end

  defp spell_step_and_fixed(base, add, {:squad, squad_cost}) do
    if is_map(squad_cost) and not ManaCost.has_x?(squad_cost) do
      with {:ok, step} when step >= 1 <- min_mana_units(squad_cost),
           {:ok, fixed_base} <- min_mana_units(Map.delete(base, :X)),
           {:ok, fixed_add} <- min_mana_units(Map.delete(add, :X)) do
        {:ok, step, fixed_base + fixed_add}
      else
        _ -> :unknown
      end
    else
      :unknown
    end
  end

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
  # (CR 107.4e: `{2/c}` requires at least 1 mana unit). Any unrecognized symbol key
  # returns `:unknown` so future non-mana-payable symbols can never produce an unsound bound.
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

  # Sum every `:reduce` cost modifier that can apply to `player_id`, intentionally
  # ignoring object filters so mana-value-gated or target-gated discounts that activate
  # at larger `X` values are never missed.
  defp external_reduction_ub(modifiers, player_id) when is_list(modifiers) do
    Enum.reduce_while(modifiers, {:ok, 0}, fn mod, {:ok, acc} ->
      if mod[:kind] == :reduce and player_ok?(Map.get(mod, :players, :all), player_id) do
        case modifier_reduction_ub(mod) do
          {:ok, amt} -> {:cont, {:ok, acc + amt}}
          :unknown -> {:halt, :unknown}
        end
      else
        {:cont, {:ok, acc}}
      end
    end)
  end

  defp external_reduction_ub(_, _), do: :unknown

  defp modifier_reduction_ub(%{mana: mana}) when is_map(mana), do: reduction_map_ub(mana)
  defp modifier_reduction_ub(%{amount: amt}) when is_integer(amt) and amt >= 0, do: {:ok, amt}
  defp modifier_reduction_ub(_), do: :unknown

  defp self_reduction_ub(reds) when is_list(reds) do
    Enum.reduce_while(reds, {:ok, 0}, fn red, {:ok, acc} ->
      case self_reduction_entry_ub(red) do
        {:ok, amt} -> {:cont, {:ok, acc + amt}}
        :unknown -> {:halt, :unknown}
      end
    end)
  end

  defp self_reduction_ub(_), do: :unknown

  defp self_reduction_entry_ub(%{mana: mana}) when is_map(mana), do: reduction_map_ub(mana)

  defp self_reduction_entry_ub(%{amount: amt}) when is_integer(amt) and amt >= 0, do: {:ok, amt}
  defp self_reduction_entry_ub(_), do: :unknown

  defp ability_reduction_ub(facts, player_id, rules) do
    reds_map =
      get_in(rules, [Access.key(:special_rules), Access.key(:ability_cost_reductions)]) || %{}

    lists =
      []
      |> maybe_append_ability_reds(facts.cycling?, :cycling, player_id, reds_map)
      |> maybe_append_ability_reds(facts.ninjutsu?, :ninjutsu, player_id, reds_map)

    Enum.reduce_while(lists, {:ok, 0}, fn mc, {:ok, acc} ->
      case reduction_map_ub(mc) do
        {:ok, amt} -> {:cont, {:ok, acc + amt}}
        :unknown -> {:halt, :unknown}
      end
    end)
  end

  defp maybe_append_ability_reds(acc, true, kind, player_id, reds_map) do
    acc ++ Map.get(reds_map, {kind, player_id}, []) ++ Map.get(reds_map, {kind, :all}, [])
  end

  defp maybe_append_ability_reds(acc, _, _kind, _player_id, _reds_map), do: acc

  defp reduction_map_ub(nil), do: {:ok, 0}

  defp reduction_map_ub(map) when is_map(map) do
    Enum.reduce_while(map, {:ok, 0}, fn
      {_k, 0}, {:ok, acc} ->
        {:cont, {:ok, acc}}

      {k, v}, {:ok, acc} when k in @known_reduction_keys and is_integer(v) and v > 0 ->
        {:cont, {:ok, acc + v}}

      _, _ ->
        {:halt, :unknown}
    end)
  end

  defp reduction_map_ub(_), do: :unknown

  defp player_ok?(%MapSet{} = set, player_id), do: MapSet.member?(set, player_id)
  defp player_ok?(:all, _player_id), do: true
  defp player_ok?(_, _), do: false

  defp references_x?(:x), do: true
  defp references_x?(term) when is_tuple(term), do: references_x?(Tuple.to_list(term))
  defp references_x?(term) when is_list(term), do: Enum.any?(term, &references_x?/1)
  defp references_x?(term) when is_map(term), do: references_x?(Map.values(term))
  defp references_x?(_), do: false
end
