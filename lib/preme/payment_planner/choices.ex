defmodule Preme.PaymentPlanner.Choices do
  @moduledoc "Lazy object and mana choices for engine continuations."

  alias Preme.ManaCost
  alias Preme.ManaPool
  alias Preme.PaymentPlanner.D1Solver
  alias Preme.Prompt.PaymentSpec
  alias Preme.Stack

  def subsets(items, min, max, repeat \\ false) do
    Stream.flat_map(min..max//1, &choose(items, &1, repeat))
  end

  defp choose(_, 0, _), do: [[]]
  defp choose([], _, _), do: []
  defp choose(items, n, false) when length(items) < n, do: []

  defp choose([head | tail] = items, n, repeat) do
    Stream.flat_map([true, false], fn
      true -> choose(if(repeat, do: items, else: tail), n - 1, repeat) |> Stream.map(&[head | &1])
      false -> choose(tail, n, repeat)
    end)
  end

  def objects(state, %{options: opts} = prompt) do
    first =
      case Stack.solve_pending_cost_prompt(state, prompt) do
        {:ok, answer} -> [answer]
        :error -> []
      end

    min = opts[:min] || opts[:count] || 0
    max = opts[:max] || opts[:count] || length(opts.candidates)
    candidates = order_objects(state, opts, first)
    Stream.concat(first, subsets(candidates, min, max) |> Stream.reject(&(&1 in first)))
  end

  # Try one of each kind before revisiting similar objects. Keep all identities
  # as fallbacks because effects and later costs can reference individual IDs.
  defp order_objects(state, %{cost_kind: kind, count: 1, candidates: ids}, first)
       when kind in [:sacrifice, :discard] do
    key = fn id ->
      obj = state.objects[id]
      {obj.base, obj.counters, obj.tapped?, obj.attached_to, obj.choices}
    end

    representatives = Enum.uniq_by(List.flatten(first) ++ ids, key)
    representatives ++ (ids -- representatives)
  end

  defp order_objects(_, opts, _), do: opts.candidates

  def action({:activate_mana_ability, _, _} = action), do: action
  def action(answer), do: {:respond, answer}

  def inner(_, %{kind: :choose_mana, options: %{any_combination?: true} = opts}) do
    n = opts[:count] || opts.amount
    subsets(opts.allowed, n, n, true)
  end

  def inner(_, %{kind: :choose_mana, options: opts}), do: opts.allowed
  def inner(_, %{kind: :choose_hybrid, options: opts}), do: opts.alternatives
  def inner(state, %{kind: :pay_cost_objects} = prompt), do: objects(state, prompt)

  def inner(_, %{kind: :choose_x, options: opts}) do
    min = opts[:min] || 0
    if opts[:max], do: min..opts.max//1, else: Stream.concat(min..(min + 15), [:unsupported])
  end

  def inner(_, %{kind: :choose_replacement, options: opts}) do
    Enum.map(opts[:candidates] || opts[:effects] || [], fn
      %{id: id} -> id
      choice -> choice
    end)
  end

  def inner(_, %{kind: :order_graveyard_cards, options: opts}), do: [opts.cards]

  def inner(state, %{kind: :pay_mana, player_id: pid, options: %{cost: cost}}) do
    # Inner payments are mana ability activations. Preserve spell bonuses
    # just as the flow solver does for a one-unit filter (CR 106.6).
    pool = state.players[pid].mana_pool
    answers = payments(pool, cost)

    if ManaPool.has_bonus?(pool) do
      {preferred, tags} = preferred_input(state, pid, pool, cost)

      Stream.concat(preferred, Stream.reject(answers, &(&1 in preferred)))
      |> Stream.map(&Map.put(&1, :tags, tags))
    else
      answers
    end
  end

  def inner(_, _), do: [:unsupported]

  # Tag selection alone only orders units within one class. Price the
  # input across classes too, retaining all alternatives for later demands.
  defp preferred_input(state, pid, pool, cost) do
    {:ok, spec} = PaymentSpec.from_state(state, pid, [])
    context = spec.spend_context
    counts = ManaPool.bonus_counts(pool, context, [])
    priced = Map.put(context, :bonus_counts, counts)
    tags = ManaPool.automatic_tags(pool, context, [])

    case D1Solver.solve(pool, [], cost, priced, false) do
      {:ok, plan} -> {[%{pay: plan.unit_allocation}], tags}
      :infeasible -> {[], tags}
    end
  end

  def payments(pool, cost) do
    cost
    |> ManaCost.expand_hybrid_2_costs()
    |> Enum.map(&ManaCost.mana_value/1)
    |> Enum.uniq()
    |> Stream.flat_map(&allocations(ManaPool.unit_class_counts(pool), &1, %{}))
  end

  defp allocations(_, 0, acc), do: [%{pay: acc}]
  defp allocations([], _, _), do: []

  defp allocations([{key, n} | rest], need, acc) do
    lower = max(0, need - Enum.sum_by(rest, &elem(&1, 1)))

    Stream.flat_map(min(n, need)..lower//-1, fn used ->
      next = if used > 0, do: Map.put(acc, key, used), else: acc
      allocations(rest, need - used, next)
    end)
  end
end
