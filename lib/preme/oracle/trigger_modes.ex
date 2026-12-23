defmodule Preme.Oracle.TriggerModes do
  @moduledoc """
  Consumes modal trigger choices for `Preme.Oracle.StepExecutor` and queues
  per-mode targets in printed mode order (CR 700.2d).

  Top-level `"mode"` choices are accepted only when every chosen mode takes no
  targets; modal triggers whose chosen modes require targets are resolved from
  matching `trigger_targets` entries, with optional `divide` maps bound per
  trigger instance so targets and divisions cannot leak across instances.
  """

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TargetDivision
  alias Preme.Oracle.TargetSlots

  @doc """
  Pops a modal choice for a triggered ability `:choose_modes` prompt from
  `pool`.

  Checks top-level `"mode"` first (rejecting it if any chosen mode requires
  targets), then falls back to matching `trigger_targets` entries for
  `{opts.source_entity_id, opts.line}` and `from_opts`. For list modes and
  single-integer modes carrying `"divide"`, binds any `"divide"` and stashes
  per-mode target queues on `pool` keyed by `{pid, opts.trigger_id}`.

  Returns `{:ok, mode_val, next_pool}`, `:none`, or `{:fail, reason}`.
  """
  def pop(pool, pid, opts, labels, from_opts) do
    case ChoicePool.pop_legal(pool, pid, "mode") do
      {:ok, mode_val, next_pool} ->
        if selected_modes_targetless?(Map.get(opts, :modes, []), mode_val) do
          {:ok, mode_val, next_pool}
        else
          {:fail,
           "top-level mode choice is only allowed for a modal trigger whose chosen mode(s) need no targets; use trigger_targets instead"}
        end

      :none ->
        pop_trigger_targets_mode(pool, pid, opts, labels, from_opts)
    end
  end

  defp pop_trigger_targets_mode(pool, pid, opts, labels, from_opts) do
    case ChoicePool.pop_trigger_mode_entry(
           pool,
           pid,
           opts.source_entity_id,
           opts.line,
           labels,
           from_opts
         ) do
      {:ok, %{"mode" => mode_val, "targets" => targets} = entry, next_pool}
      when is_list(mode_val) ->
        stash_modal_trigger_targets(
          next_pool,
          pid,
          opts,
          mode_val,
          targets,
          entry["divide"],
          mode_val
        )

      {:ok, %{"mode" => mode_val, "targets" => targets} = entry, next_pool} ->
        if Map.has_key?(entry, "divide") do
          # A single-integer mode carrying a `divide` is stashed per trigger instance like a
          # mode list so neither its targets nor its division can leak onto another instance of
          # the same trigger. `TargetSlots.mode_queues/3` expects list-shaped inputs, so the
          # entry is wrapped only for queuing while `:choose_modes` still receives the scalar
          # `mode_val` (keeping `new_targets` flat for single-integer modes).
          stash_modal_trigger_targets(
            next_pool,
            pid,
            opts,
            [mode_val],
            [targets],
            entry["divide"],
            mode_val
          )
        else
          # Single integer mode with targets and no divide: preserve the exact existing flow.
          ChoicePool.pop_trigger_mode(
            pool,
            pid,
            opts.source_entity_id,
            opts.line,
            labels,
            from_opts
          )
        end

      {:ok, %{"mode" => _mode_val, "divide" => _divide} = entry, _next_pool} ->
        {:fail, "#{pid}.trigger_targets entry with divide but no targets: #{inspect(entry)}"}

      {:ok, %{"mode" => mode_val}, next_pool} ->
        {:ok, mode_val, next_pool}

      :none ->
        :none
    end
  end

  # `mode_val`/`targets` are the per-mode values handed to `TargetSlots.mode_queues/3`;
  # `answer_mode` is what `:choose_modes` is answered with, which for a single-integer entry
  # is the scalar and not the one-element list.
  defp stash_modal_trigger_targets(pool, pid, opts, mode_val, targets, divide, answer_mode) do
    with {:ok, next_pool} <-
           TargetDivision.bind(pool, pid, opts.trigger_id, targets, divide, "trigger_targets"),
         {:ok, queued} <- stash_mode_queues(next_pool, pid, opts, mode_val, targets) do
      {:ok, answer_mode, queued}
    end
  end

  defp stash_mode_queues(pool, pid, opts, mode_val, targets) do
    case TargetSlots.mode_queues(Map.get(opts, :modes, []), mode_val, targets) do
      {:ok, []} ->
        # Every chosen mode is targetless: the engine asks nothing more, so a `divide`
        # bound here is left for `ChoicePool.check_all_used/1` to report as unused.
        {:ok, pool}

      {:ok, queues} ->
        {:ok,
         ChoicePool.put_trigger_target_rest(pool, pid, opts.trigger_id, {:mode_queues, queues})}

      {:error, {_tag, msg}} ->
        {:fail, msg}
    end
  end

  @doc """
  Records a list-shaped mode selection order on `ctx.trigger_mode_orders` keyed
  by `opts.trigger_id` so later retargeting (`new_targets`) can align nested
  target lists with the originally chosen mode order.

  Scalar mode choices and prompts without an integer `trigger_id` leave `ctx`
  unchanged.
  """
  def record_order(ctx, opts, mode_val) when is_list(mode_val) do
    case Map.get(opts, :trigger_id) do
      tid when is_integer(tid) ->
        %{ctx | trigger_mode_orders: Map.put(ctx.trigger_mode_orders, tid, mode_val)}

      _ ->
        ctx
    end
  end

  def record_order(ctx, _opts, _mode_val), do: ctx

  defp selected_modes_targetless?(modes, mode_val) do
    by_id = Map.new(modes, &{&1.id, &1})

    Enum.all?(List.wrap(mode_val), fn mid ->
      case Map.get(by_id, mid) do
        %{targets: []} -> true
        %{targets: [_ | _]} -> false
        nil -> true
      end
    end)
  end
end
