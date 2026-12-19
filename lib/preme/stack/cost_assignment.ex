defmodule Preme.Stack.CostAssignment do
  @moduledoc """
  Chooses an answer to a pending Stack prompt while reserving resources for
  later costs. The prompt continuation still belongs to Preme.Stack.
  """

  alias Preme.Characteristics
  alias Preme.CostSolver
  alias Preme.Prompt
  alias Preme.Stack.CostCandidates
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

    rest_demands = CostDemands.spell(state, player_id, cast_ctx, rest, cost_kind, chars_map)

    choose_first([{count, ordered} | rest_demands])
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
       when kind in [:sacrifice, :return, :exile_permanent] do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_leave = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())

    rest_demands = CostDemands.leaves(state, player_id, src_obj, rest, excluded_leave, chars_map)

    choose_first([{count, ordered} | rest_demands])
  end

  defp solve_activation(
         state,
         player_id,
         pay_ctx,
         %{cost_kind: :discard, count: count, candidates: candidates},
         rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_leave = Map.get(pay_ctx, :selected_cost_oids, MapSet.new())

    random_discards =
      Enum.filter(pay_ctx.ability.cost, &match?({:discard_random, _, _}, &1))

    rest_demands =
      CostDemands.discards(
        state,
        player_id,
        src_obj,
        rest ++ random_discards,
        excluded_leave,
        chars_map
      )

    choose_first([{count, ordered} | rest_demands])
  end

  defp solve_activation(
         _state,
         _player_id,
         _pay_ctx,
         %{cost_kind: :reveal_from_hand, count: count, candidates: candidates},
         _rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    if length(ordered) >= count, do: {:ok, Enum.take(ordered, count)}, else: :error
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

    choose_first([{count, ordered} | rest_demands])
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
         pay_ctx,
         %{
           cost_kind: :tap,
           mode: :min_total_power,
           min_power: min_power,
           candidate_powers: powers
         },
         rest,
         _opts
       ) do
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_tap = Map.get(pay_ctx, :selected_tap_oids, MapSet.new())

    rest_tap_demands = CostDemands.taps(state, player_id, src_obj, rest, excluded_tap, chars_map)

    has_extra_crew? =
      Enum.any?(rest, fn
        {:tap_creatures_total_power, n} when is_integer(n) and n > 0 -> true
        _ -> false
      end)

    if has_extra_crew? do
      :error
    else
      case CostSolver.find_tap_with_crew_assignment(rest_tap_demands, powers, min_power) do
        {:ok, _tap_assigns, crew_oids} ->
          {:ok, trim_crew_oids_to_power(crew_oids, powers, min_power)}

        :error ->
          :error
      end
    end
  end

  defp solve_activation(
         state,
         player_id,
         pay_ctx,
         %{cost_kind: :tap, count: count, candidates: candidates},
         rest,
         opts
       ) do
    ordered = reorder_candidates_prefer_non_self(candidates, Keyword.get(opts, :prefer_non_self))
    src_obj = CostCandidates.source(state, pay_ctx.source_oid)
    chars_map = Characteristics.all(state)
    excluded_tap = Map.get(pay_ctx, :selected_tap_oids, MapSet.new())

    rest_tap_demands = CostDemands.taps(state, player_id, src_obj, rest, excluded_tap, chars_map)

    all_demands = [{count, ordered} | rest_tap_demands]

    solve_tap_with_optional_crew(
      state,
      player_id,
      pay_ctx.source_oid,
      excluded_tap,
      chars_map,
      all_demands,
      rest
    )
  end

  defp solve_activation(_state, _player_id, _pay_ctx, _cont, _rest, _opts), do: :error

  defp solve_tap_with_optional_crew(
         state,
         player_id,
         source_oid,
         excluded_tap,
         chars_map,
         demands,
         rest
       ) do
    case CostDemands.crew_power(rest) do
      {:ok, nil} ->
        choose_first(demands)

      {:ok, crew_power} ->
        crew_powers =
          state
          |> CostCandidates.crew(player_id, source_oid, excluded_tap, chars_map)
          |> Map.new(&{&1.object_id, &1.power})

        case CostSolver.find_tap_with_crew_assignment(demands, crew_powers, crew_power) do
          {:ok, [chosen | _], _crew} -> {:ok, chosen}
          :error -> :error
        end

      :multiple ->
        :error
    end
  end

  defp reorder_candidates_prefer_non_self(cands, nil), do: cands

  defp reorder_candidates_prefer_non_self(cands, oid) do
    {self_list, non_self} = Enum.split_with(cands, &(&1 == oid))
    non_self ++ self_list
  end

  defp trim_crew_oids_to_power(_oids, _powers, min_power) when min_power <= 0, do: []

  defp trim_crew_oids_to_power(oids, powers, min_power) do
    {chosen, _sum} =
      Enum.reduce_while(oids, {[], 0}, fn oid, {acc, sum} ->
        p = Map.get(powers, oid, 0)
        next_acc = [oid | acc]
        next_sum = sum + p

        if next_sum >= min_power,
          do: {:halt, {next_acc, next_sum}},
          else: {:cont, {next_acc, next_sum}}
      end)

    Enum.reverse(chosen)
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
