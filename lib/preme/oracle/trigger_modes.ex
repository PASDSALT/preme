defmodule Preme.Oracle.TriggerModes do
  @moduledoc "Consumes modal trigger choices and queues their targets in printed order."

  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TargetDivision
  alias Preme.Oracle.TargetSlots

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
          # Review (Finding 3): a single-integer mode carrying a `divide` is stashed per
          # trigger instance like a mode list, so neither its targets nor its divide can leak
          # onto another instance of the same trigger. `TargetSlots.mode_queues/3` wants one
          # mode and one target list per chosen mode, so the entry is wrapped for the queues
          # only: the answer handed back to `:choose_modes` is still the scalar `mode_val`
          # (SCENARIOS.md: `new_targets` is flat for a single-integer `mode`).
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
