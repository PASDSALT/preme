defmodule Preme.Oracle.TriggerAnswers do
  @moduledoc """
  Resolves `:choose_targets` prompts for triggered abilities on behalf of
  `Preme.Oracle.StepExecutor`.

  Enforces per-trigger isolation of queued multi-slot targets and `divide` maps,
  probes matching `illegal.trigger_targets` entries (including multi-slot chains
  and follow-up `:divide_among_targets` prompts) without mutating the live game
  state, partitions multi-slot target lists via `Preme.Oracle.TargetSlots`, and
  applies unambiguous default answers when no explicit choice is provided.
  """
  alias Preme.Engine
  alias Preme.Oracle.ChoicePool
  alias Preme.Oracle.TargetDivision
  alias Preme.Oracle.TargetRefs
  alias Preme.Oracle.TargetSlots
  alias Preme.Projection
  alias Preme.Prompt
  alias Preme.TargetSpec

  @doc """
  Computes the target response for a triggered ability's `:choose_targets`
  prompt for `pid`.

  On slot 1, verifies no leftover multi-slot target or division state remains
  from an earlier trigger and probes any matching `illegal.trigger_targets`
  entry first. Then consumes either stashed continuation targets for this
  `trigger_id` or a matching legal `trigger_targets` entry from `pool`, falling
  back to an unambiguous default (or `{:try_illegal, pool}` when `mode == :illegal`).

  Returns `{:submit, target_refs, next_pool}`, `{:try_illegal, pool}`, or
  `{:fail, reason}`.
  """
  def answer(ctx, pid, prompt, pool, mode) do
    view = Projection.omniscient(ctx.state)
    opts = prompt.options
    trigger_id = Map.get(opts, :trigger_id)
    slot_idx = Map.get(opts, :slot_index, 1)

    with :ok <- check_no_other_trigger_rest(slot_idx, pool, pid, trigger_id),
         {:ok, pool} <-
           maybe_test_first_slot_illegal_trigger(slot_idx, ctx, view, pid, opts, pool) do
      case existing_trigger_target_rest(slot_idx, pool, pid, trigger_id) do
        rest when is_list(rest) ->
          prepare_target_slot(ctx, view, pid, opts, rest, pool)

        {:mode_queues, queues} ->
          prepare_target_slot(
            ctx,
            view,
            pid,
            opts,
            {:mode_queues, queues},
            pool
          )

        nil ->
          answer_trigger_targets_from_pool(ctx, view, pid, prompt, pool, mode)
      end
    end
  end

  defp check_no_other_trigger_rest(1, pool, pid, trigger_id) do
    cond do
      ChoicePool.has_other_trigger_target_rest?(pool, pid, trigger_id) ->
        {:fail, "unused trigger_targets remaining from previous trigger for #{pid}"}

      ChoicePool.has_other_trigger_divide?(pool, pid, trigger_id) ->
        {:fail, "unused trigger_targets divide remaining from previous trigger for #{pid}"}

      true ->
        :ok
    end
  end

  defp check_no_other_trigger_rest(_slot_idx, _pool, _pid, _trigger_id), do: :ok

  defp maybe_test_first_slot_illegal_trigger(1, ctx, view, pid, opts, pool) do
    from_opts = trigger_from_opts(opts)

    maybe_test_illegal_trigger_target(
      ctx,
      view,
      pid,
      opts.source_entity_id,
      opts.line,
      pool,
      from_opts
    )
  end

  defp maybe_test_first_slot_illegal_trigger(_slot_idx, _ctx, _view, _pid, _opts, pool),
    do: {:ok, pool}

  defp existing_trigger_target_rest(slot_idx, pool, pid, trigger_id) when slot_idx > 1,
    do: ChoicePool.trigger_target_rest(pool, pid, trigger_id)

  defp existing_trigger_target_rest(1, pool, pid, trigger_id) do
    case ChoicePool.trigger_target_rest(pool, pid, trigger_id) do
      {:mode_queues, _} = mq -> mq
      _ -> nil
    end
  end

  defp existing_trigger_target_rest(_slot_idx, _pool, _pid, _trigger_id), do: nil

  defp trigger_from_opts(opts) do
    [
      from_entity_id: Map.get(opts, :from_entity_id),
      from_line: Map.get(opts, :from_line),
      for_entity_id: Map.get(opts, :for_entity_id)
    ]
  end

  defp answer_trigger_targets_from_pool(ctx, view, pid, prompt, pool, mode) do
    opts = prompt.options
    from_opts = trigger_from_opts(opts)

    case ChoicePool.pop_trigger_target(
           pool,
           pid,
           opts.source_entity_id,
           opts.line,
           ctx.labels,
           from_opts
         ) do
      {:ok, %{"mode" => _} = entry, _next_pool} ->
        {:fail, "unused mode key in #{pid}.trigger_targets entry: #{inspect(entry)}"}

      {:ok, entry, next_pool} ->
        with :ok <- require_entry_targets(entry, pid),
             {:ok, bound_pool} <-
               TargetDivision.bind(
                 next_pool,
                 pid,
                 opts.trigger_id,
                 entry["targets"],
                 entry["divide"],
                 "trigger_targets"
               ) do
          prepare_target_slot(
            ctx,
            view,
            pid,
            opts,
            entry["targets"],
            bound_pool
          )
        end

      :none ->
        answer_trigger_targets_default(pid, prompt, pool, mode)
    end
  end

  # Preflight rejects a `trigger_targets` entry with neither `"targets"` nor `"mode"`, and a
  # `"mode"` entry never reaches here, so an entry without `"targets"` at this point means the
  # executor was driven without preflight: fail loudly rather than answer with `nil`.
  defp require_entry_targets(%{"targets" => targets}, _pid) when is_list(targets), do: :ok

  defp require_entry_targets(entry, pid),
    do: {:fail, "#{pid}.trigger_targets entry without targets: #{inspect(entry)}"}

  defp prepare_target_slot(
         ctx,
         view,
         pid,
         opts,
         rem_targets,
         pool
       ) do
    slot_idx = Map.get(opts, :slot_index, 1)
    total_slots = Map.get(opts, :total_slots, 1)
    trigger_id = Map.get(opts, :trigger_id)
    {_min, max} = TargetSpec.count_bounds(opts.spec)
    divide_map = ChoicePool.get_trigger_divide(pool, pid, trigger_id)

    with {:ok, slot_labels, next_rest} <-
           TargetSlots.trigger_slot(
             rem_targets,
             slot_idx,
             total_slots,
             max,
             opts,
             divide_map
           ),
         :ok <- validate_divided_slot(opts, slot_labels, divide_map, pid),
         {:ok, refs} <- TargetRefs.list(view, ctx.labels, slot_labels) do
      next_pool =
        update_trigger_target_rest(pool, pid, trigger_id, slot_idx, total_slots, next_rest)

      {:submit, refs, next_pool}
    end
  end

  defp validate_divided_slot(opts, slot_labels, divide_map, pid)
       when not is_nil(opts.spec.divide) and is_map(divide_map),
       do: TargetDivision.validate_slot_labels(opts, slot_labels, divide_map, pid)

  defp validate_divided_slot(_opts, _slot_labels, _divide_map, _pid), do: :ok

  defp update_trigger_target_rest(pool, pid, trigger_id, slot_idx, total_slots, next_rest) do
    if slot_idx < total_slots,
      do: ChoicePool.put_trigger_target_rest(pool, pid, trigger_id, next_rest),
      else: ChoicePool.delete_trigger_target_rest(pool, pid, trigger_id)
  end

  defp answer_trigger_targets_default(_pid, _prompt, pool, :illegal) do
    {:try_illegal, pool}
  end

  defp answer_trigger_targets_default(pid, prompt, pool, _mode) do
    opts = prompt.options
    {min, max} = TargetSpec.count_bounds(opts.spec)
    legal = opts.legal_targets

    cond do
      min > 0 and length(legal) == min and (max == :infinity or min <= max) ->
        {:submit, legal, pool}

      min == 0 and (max == 0 or legal == []) ->
        {:submit, [], pool}

      true ->
        {:fail, "unanswered question: choose_targets for #{pid}'s trigger (#{opts.source_name})"}
    end
  end

  defp maybe_test_illegal_trigger_target(ctx, _view, pid, source_eid, line, pool, from_opts) do
    case ChoicePool.pop_illegal_trigger_target(pool, pid, source_eid, line, ctx.labels, from_opts) do
      :none ->
        {:ok, pool}

      {:ok, %{"mode" => _} = bad_entry, _next_pool} ->
        {:fail, "unused mode key in #{pid}.illegal.trigger_targets entry: #{inspect(bad_entry)}"}

      {:ok, bad_entry, next_pool} ->
        with {:ok, bad_divide} <- TargetDivision.check_illegal_entry(bad_entry, pid) do
          prompt = Projection.omniscient(ctx.state).pending_prompt

          run_illegal_trigger_targets(
            ctx.state,
            pid,
            ctx.labels,
            prompt,
            bad_entry["targets"],
            next_pool,
            "illegal choice #{pid}.illegal.trigger_targets was accepted by engine",
            bad_divide
          )
        end
    end
  end

  @doc """
  Probes an `illegal.trigger_targets` target list (and optional `bad_divide`)
  against `state`, stepping through any multi-slot `:choose_targets` chain and
  subsequent `:divide_among_targets` prompt for the same `trigger_id`.

  Returns `{:ok, next_pool}` when the engine rejects either a target slot or
  the division, or `{:fail, reason}` if the engine accepts the complete trigger
  or the division/labels fail adapter-side validation.
  """
  def run_illegal_trigger_targets(
        state,
        pid,
        labels,
        prompt,
        rem_targets,
        next_pool,
        accept_msg,
        bad_divide
      ) do
    view = Projection.omniscient(state)
    opts = prompt.options
    {_min, max} = TargetSpec.count_bounds(opts.spec)
    slot_idx = Map.get(opts, :slot_index, 1)
    total_slots = Map.get(opts, :total_slots, 1)

    with {:ok, slot_labels, rest_targets} <-
           TargetSlots.illegal_trigger_slot(
             rem_targets,
             slot_idx,
             total_slots,
             max,
             opts,
             bad_divide
           ),
         :ok <- validate_divided_slot(opts, slot_labels, bad_divide, pid),
         {:ok, bad_refs} <- TargetRefs.list(view, labels, slot_labels) do
      case Engine.handle_action(state, pid, {:respond, bad_refs}) do
        {:error, _reason} ->
          # The engine refused the targets before asking for a division, so the
          # refused `divide` is not treated as an unused answer.
          {:ok, next_pool}

        {:awaiting_input, ^pid, %Prompt{kind: :choose_targets} = next_prompt, next_state, _evs}
        when slot_idx < total_slots ->
          continue_illegal_trigger_targets(
            next_state,
            pid,
            labels,
            opts,
            next_prompt,
            rest_targets,
            {next_pool, accept_msg, bad_divide}
          )

        {:awaiting_input, ^pid, %Prompt{kind: :divide_among_targets} = div_prompt, div_state,
         _evs}
        when is_map(bad_divide) ->
          run_illegal_trigger_divide(
            div_state,
            pid,
            labels,
            opts,
            div_prompt,
            bad_divide,
            next_pool,
            accept_msg
          )

        _accepted ->
          {:fail, accept_msg}
      end
    end
  end

  # Offers the refused division to the engine and requires it to refuse it (CR 601.2d:
  # every target must get at least 1, and the shares must add up to the total).
  defp run_illegal_trigger_divide(
         div_state,
         pid,
         labels,
         opts,
         div_prompt,
         bad_divide,
         next_pool,
         accept_msg
       ) do
    if Map.get(div_prompt.options, :trigger_id) == Map.get(opts, :trigger_id) do
      refuse_trigger_division(
        div_state,
        pid,
        labels,
        div_prompt,
        bad_divide,
        next_pool,
        accept_msg
      )
    else
      {:fail, accept_msg}
    end
  end

  defp refuse_trigger_division(div_state, pid, labels, div_prompt, bad_divide, next_pool, msg) do
    view = Projection.omniscient(div_state)

    with {:ok, div_map} <- TargetDivision.translate(view, labels, bad_divide),
         :ok <-
           TargetDivision.verify_prompt_keys(
             div_map,
             Map.get(div_prompt.options, :targets),
             bad_divide,
             pid
           ) do
      case Engine.handle_action(div_state, pid, {:respond, div_map}) do
        {:error, _reason} -> {:ok, next_pool}
        _accepted -> {:fail, msg}
      end
    end
  end

  # `trial` bundles `{next_pool, accept_msg, bad_divide}` for the multi-slot continuation.
  defp continue_illegal_trigger_targets(
         next_state,
         pid,
         labels,
         prev_opts,
         next_prompt,
         rest_targets,
         trial
       ) do
    {next_pool, accept_msg, bad_divide} = trial
    slot_idx = Map.get(prev_opts, :slot_index, 1)

    same_trigger? =
      Map.get(next_prompt.options, :trigger_id) == Map.get(prev_opts, :trigger_id) and
        Map.get(next_prompt.options, :slot_index) == slot_idx + 1

    if same_trigger? do
      run_illegal_trigger_targets(
        next_state,
        pid,
        labels,
        next_prompt,
        rest_targets,
        next_pool,
        accept_msg,
        bad_divide
      )
    else
      {:fail, accept_msg}
    end
  end
end
