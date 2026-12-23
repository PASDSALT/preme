defmodule Preme.PaymentPlanner.Search do
  @moduledoc """
  Bounded backtracking search over real CR 601.2g mana-ability transitions for
  `Preme.PaymentPlanner`.

  Invoked when the initial flow solve cannot produce an engine-verified payment
  (for example, set-aside non-self-only mana abilities, battlefield-altering
  sources, interactive costs, nested CR 605.3c mana payments, helper
  combinations under `:all_sources`, or post-payment `:continue` checks).

  Each search node represents a return to the original outer payment prompt.
  Inner-prompt answers are recorded in order for deterministic activation
  replay. The work budget and visited-state set are threaded explicitly through
  alternatives and never persisted into `Preme.GameState`. Any search cutoff
  (work budget, depth cap, inner-prompt cap, or unsupported inner prompt)
  produces `{:unknown, _}` rather than a false proof of impossibility.
  """

  alias Preme.Engine
  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentConstraints
  alias Preme.PaymentPlanner
  alias Preme.PaymentPlanner.Choices
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.PaymentPlanner.Helpers
  alias Preme.PaymentPlanner.Prober
  alias Preme.PaymentPlanner.Resources
  alias Preme.PaymentPlanner.Result
  alias Preme.Prompt.PaymentSpec
  alias Preme.Stack

  @limit 128
  @depth 32
  @no {:no, :cannot_pay, :branch}
  @unknown {:unknown, :set_aside_sources}

  @doc """
  Initializes the threaded search work map for `:plan` or `:feasibility`
  queries, defaulting `:search_budget` to `#{@limit}`.
  """
  def work(opts, purpose),
    do: %{
      purpose: purpose,
      remaining: Keyword.get(opts, :search_budget, @limit),
      seen: MapSet.new()
    }

  @doc """
  Applies an optional `:continue` continuation check to a verified payment
  result, threading `work.remaining` when `:continue` has arity 2.

  Translates `:yes` to the verified payment, `:no` to
  `{:error, :unpayable_cost}`, and `:unknown` to
  `{:error, {:unsure, :verification_failed}}`. Non-`{:ok, _, _}` inputs pass
  through unchanged.
  """
  def assess({:ok, _, after_pay} = paid, opts, work) do
    {answer, remaining} =
      case opts[:continue] do
        nil -> {:yes, work.remaining}
        continue when is_function(continue, 1) -> {continue.(after_pay), work.remaining}
        continue -> continue.(after_pay, work.remaining)
      end

    result =
      case answer do
        :yes -> paid
        :no -> {:error, :unpayable_cost}
        :unknown -> {:error, {:unsure, :verification_failed}}
      end

    {result, %{work | remaining: remaining}}
  end

  def assess(error, _, work), do: {error, work}

  @doc """
  Resolves a payment query starting from the initial flow-solver outcome
  `initial`, searching real engine transitions when needed.

  Returns `{answer, catalog, remaining_budget}`. On `:plan` queries, when
  search added steps or the plan came from the heuristic fallback solver,
  greedily prunes any activation whose deletion still verifies on replay.
  """
  def resolve(state, spec, cat, initial, opts, work) do
    policy = Keyword.get(opts, :sources, :auto)

    ctx = %{
      pid: cat.player_id,
      policy: policy,
      opts: Keyword.drop(opts, [:snapshot, :probes]),
      outer: state.pending_prompt.id
    }

    node = %{state: state, spec: spec, cat: cat, steps: [], events: [], ctx: ctx}
    {result, work} = explore(node, initial, work)

    {answer, work} =
      case result do
        {:yes, {:ok, plan, result} = paid} ->
          clean = {:ok, Map.delete(plan, :fallback?), result}

          if work.purpose == :plan and (paid != initial or plan[:fallback?] == true),
            do: prune(node, clean, 0, work),
            else: {clean, work}

        {:unknown, reason} ->
          {{:error, {:unsure, reason}}, work}

        {:no, _, _} ->
          {exhausted(node, initial), work}
      end

    {answer, cat, work.remaining}
  end

  # Search steps can enable a later activation without supplying mana.
  # Remove a step only if the full continuation still succeeds on replay.
  # A deletion may itself remove a dependency on an earlier step.
  defp prune(_, {:ok, plan, _} = paid, index, work)
       when index >= length(plan.activations), do: {paid, work}

  defp prune(node, {:ok, plan, _} = paid, index, work) do
    shorter = %{
      plan
      | activations: List.delete_at(plan.activations, index),
        step_details: List.delete_at(plan.step_details, index)
    }

    {result, work} =
      PaymentPlanner.verify_shorter_plan(node.state, node.ctx.pid, shorter, node.ctx.opts)
      |> assess(node.ctx.opts, work)

    case result do
      {:ok, _, _} -> prune(node, result, 0, work)
      _ -> prune(node, paid, index + 1, work)
    end
  end

  defp exhausted(node, {:error, {:unsure, :set_aside_sources}} = error) do
    if node.ctx.policy != :all_sources and
         Prober.unresolved?(node.state, node.cat, node.spec, node.ctx.policy),
       do: error,
       else: {:error, :cannot_pay}
  end

  defp exhausted(_, error), do: error

  defp explore(node, {:ok, _, _} = paid, work), do: {witness(node, paid), work}

  # Do not reconstruct a truncated product by enumerating activation orders.
  defp explore(_, {:error, {:unsure, :bundle_limit}}, work),
    do: {@unknown, %{work | remaining: 0}}

  defp explore(node, error, work) do
    cond do
      not needs_search?(node, error) -> {@no, work}
      length(node.steps) >= @depth -> {@unknown, work}
      true -> visit(node, error, work)
    end
  end

  defp needs_search?(node, {:error, :cannot_pay}), do: use_helpers?(node)
  defp needs_search?(_, _), do: true

  defp use_helpers?(%{ctx: ctx, spec: spec}) do
    case ctx.opts[:fixed_helpers] do
      nil -> ctx.policy == :all_sources and Helpers.enabled?(spec)
      [] -> false
      [_ | _] -> Helpers.enabled?(spec)
    end
  end

  defp visit(node, error, work) do
    key = {%{node.state | pending_prompt: nil}, Map.delete(node.spec, :snapshot)}

    if MapSet.member?(work.seen, key) do
      {@no, work}
    else
      work = %{work | seen: MapSet.put(work.seen, key)}

      fixed = node.ctx.opts[:fixed_helpers]

      if (node.ctx.policy == :all_sources or is_list(fixed)) and
           Helpers.shortage?(node.state, node.ctx.pid, node.spec, node.cat.entries, fixed) do
        {@no, work}
      else
        choices = choices(node, error)
        Result.alternatives(choices, work, &attempt(node, &1, &2))
      end
    end
  end

  defp choices(node, error) do
    actions = activations(node)

    case Resources.missing(node, actions) do
      :unrepairable -> []
      nil -> Stream.concat([other_payments(node, error), helper_plans(node), actions])
      resource -> Resources.repairs(node, actions, resource)
    end
  end

  defp other_payments(_, {:error, :cannot_pay}), do: []
  defp other_payments(_, {:error, {:unsure, :set_aside_sources}}), do: []

  defp other_payments(node, _) do
    if node.ctx.opts[:fixed_helpers] in [nil, []], do: pool_payments(node), else: []
  end

  defp pool_payments(node) do
    node.state.players[node.ctx.pid].mana_pool
    |> Choices.payments(node.spec.cost)
    |> Stream.map(fn %{pay: units} ->
      %{unit_allocation: units, allocation: %{}, activations: [], step_details: []}
    end)
  end

  defp helper_plans(%{ctx: ctx} = node) do
    if use_helpers?(node) do
      Helpers.candidates(
        node.state,
        ctx.pid,
        node.spec,
        ctx.opts[:fixed_helpers],
        ctx.opts[:prefer_pool] || %{}
      )
    else
      []
    end
  end

  defp activations(%{spec: %{allow_mana_abilities?: false}}), do: []

  defp activations(node) do
    missing = missing_types(node)
    sacrifices = sacrifice_candidates(node.cat.entries)

    node.cat.entries
    |> Enum.reject(fn {{id, _} = key, entry} ->
      MapSet.member?(node.spec.locked_abilities, key) or
        (:tap in entry.ability.cost and node.state.objects[id].tapped?)
    end)
    |> Enum.filter(fn {key, entry} ->
      admitted?(entry, node.ctx.policy) and eligible?(node, key, entry)
    end)
    |> Enum.sort_by(fn {{id, _} = key, entry} ->
      cost = entry.ability.cost

      # Preserve a tap before sacrificing the same permanent, even when
      # only the sacrifice can provide an outstanding color.
      competing_tap? = :tap in cost and MapSet.member?(sacrifices, id)

      {not competing_tap?, not supplies?(entry, missing),
       is_nil(entry.ability[:activation_condition]), :tap not in cost, cost == [:tap], key}
    end)
    |> Enum.map(&elem(&1, 0))
    |> startable_actions(node)
  end

  defp sacrifice_candidates(entries) do
    for {_, entry} <- entries,
        outcome <- entry.outcomes,
        %{kind: :sacrifice, candidates: ids} <- outcome.object_costs,
        id <- ids,
        into: MapSet.new(),
        do: id
  end

  # An empty probe may mean no yield or an unavailable ability. Only
  # the former can be an enabler. Eligibility is refreshed after each step.
  defp eligible?(_, _, %{outcomes: [_ | _]}), do: true

  defp eligible?(node, {id, _}, entry) do
    Stack.quick_mana_ability_eligible?(
      node.state,
      node.ctx.pid,
      node.state.objects[id],
      node.spec.snapshot.chars[id],
      entry.ability,
      {:prompt, node.state.pending_prompt},
      node.spec.snapshot
    )
  end

  # Even nested payments must bottom out in an activation payable now.
  # Prefer the available inputs before opening a nested filter payment.
  # Keep all orders if any can start (CR 605.3c).
  defp startable_actions(actions, node) do
    case Enum.split_while(actions, &(not can_start?(node, &1))) do
      {_, []} -> []
      {[], ready} -> ready
      {nested, [first | rest]} -> [first | nested ++ rest]
    end
  end

  defp can_start?(node, {id, _} = key) do
    entry = node.cat.entries[key]

    case Stack.resolve_ability_mana_cost(entry.ability.cost, node.spec.snapshot.chars[id]) do
      {:ok, cost} when is_map(cost) ->
        pid = node.ctx.pid

        context =
          PaymentConstraints.ability_spend_context(node.state, pid, id, node.spec.snapshot)

        pool = node.state.players[pid].mana_pool
        ManaPool.can_pay?(pool, ManaCost.substitute_x(cost, 0), spend_context: context)

      {:ok, nil} ->
        not entry.blocked?

      {:error, _} ->
        false
    end
  end

  defp admitted?(_, :all_sources), do: true
  defp admitted?(entry, :auto), do: Enum.any?(entry.outcomes, & &1.auto_eligible?)
  defp admitted?(entry, :lands_only), do: Enum.any?(entry.outcomes, & &1.lands_only_eligible?)

  defp attempt(node, %{} = plan, work) do
    paid = PaymentPlanner.verify_plan_through_engine(node.state, node.ctx.pid, plan, node.spec)

    {result, work} = assess(paid, node.ctx.opts, work)

    case result do
      {:ok, _, _} = verified -> {witness(node, verified), work}
      {:error, {:unsure, reason}} -> {{:unknown, reason}, work}
      _ -> {@no, work}
    end
  end

  defp attempt(node, {id, ab} = key, work) do
    res = Stack.activate_mana_ability(node.state, node.ctx.pid, id, ab)
    inner(res, node, %{key: key, answers: [], events: [], color: nil}, work)
  end

  defp inner({:error, _}, _, _, work), do: {@no, work}

  defp inner(
         {:awaiting_input, pid, %{id: outer}, state, events},
         %{ctx: %{outer: outer, pid: pid}} = node,
         step,
         work
       ) do
    {id, ab} = step.key
    details = %{answers: Enum.reverse(step.answers)}
    activation = {{id, ab, step.color}, details}

    next = %{
      node
      | state: state,
        steps: [activation | node.steps],
        events: node.events ++ step.events ++ events
    }

    if Prober.safe_transition?(
         node.ctx.policy,
         node.state,
         state,
         pid,
         step.key,
         step.events ++ events
       ) do
      resume(next, work)
    else
      {@no, work}
    end
  end

  defp inner(
         {:awaiting_input, pid, prompt, state, events},
         %{ctx: %{pid: pid}} = node,
         step,
         work
       )
       when length(step.answers) < 16 do
    choices = inner_choices(state, prioritize_colors(prompt, node), node.ctx)

    Result.alternatives(choices, work, fn
      :unsupported, w ->
        {@unknown, w}

      answer, w ->
        color = if prompt.kind == :choose_mana, do: answer, else: step.color

        next = %{
          step
          | answers: [answer | step.answers],
            events: step.events ++ events,
            color: color
        }

        inner(Engine.handle_action(state, pid, Choices.action(answer)), node, next, w)
    end)
  end

  defp inner(_, _, _, work), do: {@unknown, work}

  # Try unmet demand before surplus colors. Keep every choice available for
  # filters and restrictions that may require a different intermediate color.
  defp missing_types(%{spec: spec} = node) do
    pool = node.state.players[node.ctx.pid].mana_pool
    usable = ManaPool.usable_mana(pool, spec.spend_context)

    spec.cost
    |> D1Solver.named_cost_types(spec.any_type?)
    |> Enum.filter(&(usable[&1] < Map.get(spec.cost, &1, 1)))
  end

  defp supplies?(entry, missing) do
    Enum.any?(entry.outcomes, fn outcome ->
      Enum.any?(missing, &(ManaPool.count(outcome.mana_added, &1) > 0))
    end)
  end

  defp prioritize_colors(%{kind: :choose_mana} = prompt, node) do
    missing = missing_types(node)
    update_in(prompt.options.allowed, &Enum.sort_by(&1, fn color -> color not in missing end))
  end

  defp prioritize_colors(prompt, _), do: prompt

  # CR 605.3c locks the activation in progress. Other abilities can
  # still be started here, even when starting them earlier would have
  # invalidated the first ability's activation condition.
  defp inner_choices(state, %{allow_mana_abilities?: true} = prompt, %{
         policy: :all_sources,
         pid: pid,
         opts: opts
       }) do
    more = Stream.flat_map([pid], &Prober.nested_actions(state, &1, opts))
    Stream.concat(Choices.inner(state, prompt), more)
  end

  defp inner_choices(state, prompt, _), do: Choices.inner(state, prompt)

  defp resume(%{ctx: ctx, state: state} = node, work) do
    {:ok, spec} = PaymentSpec.from_state(state, ctx.pid, ctx.opts)

    cat =
      Prober.probe_missing(
        node.cat,
        state,
        ctx.pid,
        Keyword.put(ctx.opts, :snapshot, spec.snapshot)
      )

    mode =
      if work.purpose == :plan and ManaPool.has_bonus?(state.players[ctx.pid].mana_pool),
        do: Keyword.get(ctx.opts, :mode, :optimal),
        else: :witness

    result =
      PaymentPlanner.solve_d1_payment(state, ctx.pid, spec, ctx.policy, cat, mode, ctx.opts)

    {answer, work} = assess(result, ctx.opts, work)
    explore(%{node | spec: spec, cat: cat}, answer, work)
  end

  defp witness(node, {:ok, plan, result}) do
    {acts, details} = Enum.unzip(Enum.reverse(node.steps))

    full = %{
      plan
      | activations: acts ++ plan.activations,
        step_details: details ++ plan.step_details
    }

    {:yes, {:ok, full, PaymentPlanner.prepend_events(node.events, result)}}
  end
end
