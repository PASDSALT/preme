defmodule Preme.Stack.CostAssignment do
  @moduledoc """
  Chooses an answer to a pending Stack prompt while reserving resources for
  later costs. The prompt continuation still belongs to Preme.Stack.
  """

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Prompt
  alias Preme.Stack.CostCandidates
  require Preme.Stack.DeparturePlan, as: DeparturePlan
  alias Preme.Stack.TapPlan
  alias Preme.Stack.HandPlan
  alias Preme.Stack.CostDemands
  alias Preme.Stack.CounterRemoval

  def solve(
        state,
        %Prompt{
          kind: :pay_cost_objects,
          player_id: player_id,
          continuation: {Preme.Stack, fun, %{pay_ctx: pay_ctx, remaining_costs: rest} = cont}
        },
        opts
      )
      when fun in [:handle_activate_pay_cost_objects, :handle_mana_ability_pay_cost_objects] do
    solve_activation(state, player_id, pay_ctx, cont, rest, opts)
  end

  def solve(
        state,
        %Prompt{
          kind: :pay_cost_objects,
          player_id: player_id,
          continuation:
            {Preme.Stack, :handle_pay_cost_objects,
             %{
               cast_ctx: cast_ctx,
               cost_kind: cost_kind,
               count: count,
               candidates: candidates,
               remaining_non_mana: rest
             }}
        },
        opts
      ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    chars_map = Characteristics.all(state)

    cond do
      cost_kind in [:discard, :reveal_from_hand] ->
        remaining = CostDemands.spell_hand(state, player_id, cast_ctx, rest, chars_map)
        HandPlan.answer({cost_kind, count, ordered}, remaining)

      DeparturePlan.battlefield(cost_kind) ->
        leaves = CostDemands.spell_leaves(state, player_id, cast_ctx, rest, chars_map)
        DeparturePlan.answer({count, ordered}, leaves)

      true ->
        demands = CostDemands.spell(state, player_id, cast_ctx, rest, cost_kind, chars_map)
        choose_first([{count, ordered} | demands])
    end
  end

  def solve(
        state,
        %Prompt{
          kind: :pay_cost_objects,
          player_id: pid,
          continuation:
            {Preme.SpecialActions, :handle_pay_cost_objects,
             %{
               action_ctx: ctx,
               cost_kind: kind,
               count: count,
               candidates: candidates,
               remaining_non_mana: rest
             }}
        },
        opts
      ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))

    case CostDemands.special(state, pid, ctx, rest, Characteristics.all(state)) do
      {:ok, hand, _} when kind in [:discard, :reveal_from_hand] ->
        HandPlan.answer({kind, count, ordered}, hand)

      {:ok, _, leaves} when DeparturePlan.battlefield(kind) or kind == :exile_from_graveyard ->
        DeparturePlan.answer({count, ordered}, leaves)

      _ ->
        :error
    end
  end

  def solve(
        state,
        %Prompt{
          kind: :remove_counters,
          player_id: player_id,
          continuation:
            {Preme.Stack, :handle_pay_remove_counters,
             %{
               cast_ctx: cast_ctx,
               total: total,
               candidates: candidates,
               remaining_non_mana: rest
             }}
        },
        _opts
      ) do
    chars_map = Characteristics.all(state)
    already_removed = CounterRemoval.already_removed(cast_ctx.selected_cost_events)

    {first_buckets, first_caps} = CounterRemoval.buckets(candidates)

    rc_rest = CostDemands.counters(rest)

    {rest_demands, rest_caps} =
      CounterRemoval.flow_inputs(
        state,
        player_id,
        cast_ctx.spell_id,
        rc_rest,
        already_removed,
        chars_map
      )

    all_caps = Map.merge(rest_caps, first_caps)
    demands = [{total, first_buckets} | rest_demands]

    case CostSolver.find_capacitated_assignment(demands, all_caps) do
      {:ok, [first_alloc | _]} -> {:ok, counter_buckets_to_prompt_answer(first_alloc)}
      :error -> :error
    end
  end

  def solve(_state, _prompt, _opts), do: :error

  defp solve_activation(
         state,
         player_id,
         pay_ctx,
         %{cost_kind: kind, count: count, candidates: candidates},
         rest,
         opts
       )
       when DeparturePlan.battlefield(kind) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_leave = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())

    rest_demands = CostDemands.leaves(state, player_id, src_obj, rest, excluded_leave, chars_map)

    DeparturePlan.answer({count, ordered}, rest_demands)
  end

  defp solve_activation(
         state,
         player_id,
         pay_ctx,
         %{cost_kind: kind, count: count, candidates: candidates},
         rest,
         opts
       )
       when kind in [:discard, :reveal_from_hand] do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    excluded = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())
    costs = HandPlan.remaining(rest, pay_ctx.ability.cost)

    demands =
      CostDemands.activation_hand(
        state,
        player_id,
        src_obj,
        costs,
        excluded,
        Characteristics.all(state)
      )

    HandPlan.answer({kind, count, ordered}, demands)
  end

  defp solve_activation(
         state,
         player_id,
         pay_ctx,
         %{cost_kind: :exile_from_graveyard, count: count, candidates: candidates},
         rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_leave = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())

    rest_demands =
      CostDemands.graveyard(state, player_id, src_obj, rest, excluded_leave, chars_map)

    DeparturePlan.answer({count, ordered}, rest_demands)
  end

  defp solve_activation(
         _state,
         _player_id,
         _pay_ctx,
         %{cost_kind: :add_counters_other, count: count, candidates: candidates},
         _rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    if length(ordered) >= count, do: {:ok, Enum.take(ordered, count)}, else: :error
  end

  defp solve_activation(
         state,
         player_id,
         ctx,
         %{cost_kind: :tap, mode: :min_total_power, min_power: _, candidate_powers: _} = crew,
         rest,
         _opts
       ) do
    solve_taps(state, player_id, ctx, rest, crew)
  end

  defp solve_activation(
         state,
         player_id,
         ctx,
         %{cost_kind: :tap, count: count, candidates: candidates},
         rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    solve_taps(state, player_id, ctx, rest, {count, ordered})
  end

  defp solve_activation(_state, _player_id, _pay_ctx, _cont, _rest, _opts), do: :error

  defp solve_taps(state, player_id, ctx, rest, current) do
    source = CostCandidates.source(state, ctx.source_oid)
    excluded = Map.get(ctx, :selected_tap_oids, MapSet.new())
    chars = Characteristics.all(state)

    case CostDemands.tap_plan(state, player_id, source, rest, excluded, chars, current) do
      :multiple -> :error
      plan -> TapPlan.answer(plan)
    end
  end

  defp reorder_candidates_prefer_non_self(cands, nil), do: cands

  defp reorder_candidates_prefer_non_self(cands, oid) do
    {self_list, non_self} = Enum.split_with(cands, &(&1 == oid))
    non_self ++ self_list
  end

  defp counter_buckets_to_prompt_answer(bucket_alloc) do
    Enum.reduce(bucket_alloc, %{}, fn {{oid, kind}, amt}, acc ->
      Map.update(acc, oid, %{kind => amt}, &Map.put(&1, kind, amt))
    end)
  end

  defp choose_first(demands) do
    case CostSolver.find_disjoint_assignment(demands) do
      {:ok, [chosen | _]} -> {:ok, chosen}
      :error -> :error
    end
  end
end
