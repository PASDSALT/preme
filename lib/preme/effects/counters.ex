defmodule Preme.Effects.Counters do
  @moduledoc """
  Resolve recipients and build a single proposed event batch. The VM
  retains prompt callbacks and applies the batch through EventPipeline.
  """
  alias Preme.{Events, GameObject, GameState}
  alias Preme.Division
  alias Preme.Effects.{CounterPlan, ExecutionContext}
  alias Preme.IR.Eval

  @typep result :: :skip | {:batch, [Events.event()]}
  @typep change :: {:object | :player, :add | :remove, term(), String.t(), term()}

  @spec change(GameState.t(), change(), term(), map(), map()) :: result()
  def change(state, {type, dir, subj, kind, expr}, by_pid, ctx, env) do
    case Eval.eval_int_checked(state, expr, ctx, env) do
      {:ok, n} when n > 0 ->
        events =
          case type do
            :object ->
              state
              |> Eval.resolve_objects(subj, ctx, env)
              |> Enum.map(&build_object_counter_event(dir, &1, kind, n, by_pid))

            :player ->
              state
              |> Eval.resolve_live_players_apnap(subj, ctx, env)
              |> Enum.map(&build_player_counter_event(dir, &1, kind, n, by_pid))
          end

        {:batch, events}

      _ ->
        :skip
    end
  end

  @spec divided([integer()], String.t(), map(), term()) :: [Events.event()]
  def divided(oids, kind, shares, by_pid) do
    targets = Enum.map(oids, &{:object, &1})

    for {{:object, oid}, amt} <- Division.remaining(targets, shares),
        do: build_object_counter_event(:add, oid, kind, amt, by_pid)
  end

  @spec double(GameState.t(), [integer()], :each | String.t(), term()) :: [Events.event()]
  def double(state, oids, selection, by_pid) do
    for oid <- oids,
        %GameObject{counters: counts} when is_map(counts) <- [state.objects[oid]],
        {kind, current} <- CounterPlan.existing(counts, selection),
        do: build_object_counter_event(:add, oid, kind, current, by_pid)
  end

  @spec entering(GameState.t(), term(), map(), map()) :: CounterPlan.counts()
  def entering(state, pairs, ctx, env) when is_list(pairs) do
    pairs
    |> Enum.map(fn {kind, expr} -> {kind, Eval.eval_int_checked(state, expr, ctx, env)} end)
    |> CounterPlan.entering()
  end

  def entering(_, _, _, _), do: %{}

  @spec proliferate_options(GameState.t()) :: map()
  def proliferate_options(state) do
    permanents =
      for id <- state.zones.battlefield, counter_kinds(state.objects[id]) != [], do: {:object, id}

    players =
      for pid <- state.turn_order,
          ExecutionContext.live_player?(state, pid),
          counter_kinds(state.players[pid]) != [],
          do: {:player, pid}

    candidates = permanents ++ players
    %{min: 0, max: length(candidates), candidates: candidates}
  end

  defp counter_kinds(subject), do: CounterPlan.kinds(subject.counters)

  @spec proliferate(GameState.t(), list(), term()) :: [Events.event()]
  def proliferate(state, chosen, pid) do
    Enum.flat_map(chosen, fn
      {:object, id} ->
        Enum.map(
          counter_kinds(state.objects[id]),
          &build_object_counter_event(:add, id, &1, 1, pid)
        )

      {:player, id} ->
        Enum.map(
          counter_kinds(state.players[id]),
          &build_player_counter_event(:add, id, &1, 1, pid)
        )
    end)
  end

  defp build_object_counter_event(:add, oid, kind, amount, by_pid) do
    %Events.AddCounter{object_id: oid, kind: kind, amount: amount, by_player_id: by_pid}
  end

  defp build_object_counter_event(:remove, oid, kind, amount, _by_pid) do
    %Events.RemoveCounter{object_id: oid, kind: kind, amount: amount}
  end

  defp build_player_counter_event(:add, pid, kind, amount, by_pid) do
    %Events.AddPlayerCounter{
      player_id: pid,
      kind: kind,
      amount: amount,
      by_player_id: by_pid
    }
  end

  defp build_player_counter_event(:remove, pid, kind, amount, _by_pid) do
    %Events.RemovePlayerCounter{player_id: pid, kind: kind, amount: amount}
  end
end
