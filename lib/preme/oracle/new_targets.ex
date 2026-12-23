defmodule Preme.Oracle.NewTargets do
  @moduledoc """
  Translates `new_targets` choices for copied or retargeted spells and abilities
  (CR 115.7, CR 707.10c) for `Preme.Oracle.StepExecutor`.

  Handles `"keep"`, flat target lists, modal nested target lists (reordered from
  the original cast/trigger mode order back into ascending printed `mode_id`
  order), and fused split-spell nested target lists (one sublist per half).
  """

  alias Preme.Oracle.TargetRefs

  @doc """
  Translates a `new_targets` answer (`"keep"`, flat label list, or nested
  per-mode / per-half label lists) into engine target refs for `prompt`.

  For modal and fused stack objects, per-mode or per-half target count
  mismatches whose flattened total differs from the current total are forwarded
  to the engine so the engine itself rejects invalid total target counts
  (CR 115.7d, CR 707.10c); mismatches whose flattened total still matches return
  `{:invalid_choice, reason}` so the scenario fails loudly instead of silently
  reassigning targets across modes or halves.

  Returns `{:ok, :keep}`, `{:ok, refs}`, `{:invalid_choice, reason}`, or
  `{:fail, reason}`.
  """
  def translate(_ctx, _view, _prompt, "keep"), do: {:ok, :keep}

  def translate(ctx, view, prompt, list) when is_list(list) do
    if list != [] and Enum.all?(list, &is_list/1) do
      translate_modal_new_targets(ctx, view, prompt.options, list)
    else
      translate_flat_new_targets(ctx, view, prompt.options, list)
    end
  end

  def translate(_ctx, _view, _prompt, other),
    do: {:fail, "invalid new_targets #{inspect(other)}"}

  defp translate_flat_new_targets(ctx, view, opts, list) do
    orig_oid = Map.get(opts, :copied_from_object_id) || Map.get(opts, :stack_object_id)

    cond do
      Map.has_key?(ctx.cast_mode_orders, orig_oid) ->
        {:fail,
         "flat new_targets #{inspect(list)} provided for stack object cast with a list of modes"}

      is_list(Map.get(opts, :face_slots)) ->
        {:fail, "flat new_targets #{inspect(list)} provided for fused split spell"}

      true ->
        TargetRefs.list(view, ctx.labels, list)
    end
  end

  defp translate_modal_new_targets(ctx, view, opts, nested_list) do
    mode_slots = Map.get(opts, :mode_slots)
    face_slots = Map.get(opts, :face_slots)
    orig_oid = Map.get(opts, :copied_from_object_id) || Map.get(opts, :stack_object_id)
    expected_total = opts |> Map.get(:slots, []) |> Enum.map(&length(&1.current)) |> Enum.sum()

    cond do
      is_list(face_slots) and is_nil(mode_slots) ->
        translate_fused_new_targets(ctx, view, opts, face_slots, nested_list, expected_total)

      not is_list(mode_slots) ->
        {:fail, "nested new_targets provided for non-modal stack object (missing mode_slots)"}

      length(nested_list) != length(mode_slots) ->
        msg =
          "new_targets mode count #{length(nested_list)} does not match chosen modes #{length(mode_slots)}"

        submit_or_reject_modal_new_targets(view, ctx.labels, nested_list, expected_total, msg)

      true ->
        flatten_and_translate_modal_new_targets(
          ctx,
          view,
          opts,
          orig_oid,
          mode_slots,
          nested_list
        )
    end
  end

  defp translate_fused_new_targets(ctx, view, opts, face_slots, nested_list, expected_total) do
    if length(nested_list) != length(face_slots) do
      msg =
        "new_targets half count #{length(nested_list)} does not match fused halves #{length(face_slots)}"

      submit_or_reject_modal_new_targets(view, ctx.labels, nested_list, expected_total, msg)
    else
      validate_and_translate_fused_new_targets(
        ctx,
        view,
        opts,
        face_slots,
        nested_list,
        expected_total
      )
    end
  end

  defp validate_and_translate_fused_new_targets(
         ctx,
         view,
         opts,
         face_slots,
         nested_list,
         expected_total
       ) do
    slot_counts =
      Map.new(Map.get(opts, :slots, []), fn slot ->
        {slot.slot_id, length(slot.current)}
      end)

    face_slots
    |> Enum.zip(nested_list)
    |> Enum.reduce_while({:ok, []}, &check_fused_half_new_targets(&1, &2, slot_counts))
    |> case do
      {:ok, rev_lists} ->
        TargetRefs.list(view, ctx.labels, rev_lists |> Enum.reverse() |> List.flatten())

      {:mismatch, msg} ->
        submit_or_reject_modal_new_targets(view, ctx.labels, nested_list, expected_total, msg)
    end
  end

  defp check_fused_half_new_targets({%{face: f, slot_ids: sids}, half_labels}, {:ok, acc}, counts) do
    expected = Enum.sum(Enum.map(sids, &Map.get(counts, &1, 0)))

    if length(half_labels) == expected do
      {:cont, {:ok, [half_labels | acc]}}
    else
      {:halt,
       {:mismatch,
        "new_targets for fused half #{f} gave #{length(half_labels)} target(s), expected #{expected}"}}
    end
  end

  # When the flattened total count is wrong, let the engine itself reject it
  # (CR 115.7d / CR 707.10c). When the total happens to match despite a per-mode
  # or per-half count mismatch, reject at the adapter boundary instead of
  # silently shifting targets across modes or halves.
  defp submit_or_reject_modal_new_targets(view, labels, nested_list, expected_total, msg) do
    flat = List.flatten(nested_list)

    if length(flat) != expected_total do
      TargetRefs.list(view, labels, flat)
    else
      {:invalid_choice, msg}
    end
  end

  defp flatten_and_translate_modal_new_targets(ctx, view, opts, orig_oid, mode_slots, nested_list) do
    cast_order =
      case Map.get(ctx.cast_mode_orders, orig_oid) do
        order when is_list(order) and length(order) == length(mode_slots) -> order
        _ -> Enum.map(mode_slots, & &1.mode_id)
      end

    slot_counts =
      Map.new(Map.get(opts, :slots, []), fn slot ->
        {slot.slot_id, length(slot.current)}
      end)

    expected_total = Enum.sum(Map.values(slot_counts))

    # Sort stably by mode_id (1-based printed bullet position) to match `mode_slots` order.
    ordered_lists =
      cast_order
      |> Enum.zip(nested_list)
      |> Enum.sort_by(fn {mid, _} -> mid end)
      |> Enum.map(&elem(&1, 1))

    case check_modal_new_target_counts(mode_slots, ordered_lists, slot_counts) do
      {:ok, flat_labels} ->
        TargetRefs.list(view, ctx.labels, flat_labels)

      {:mismatch, msg} ->
        submit_or_reject_modal_new_targets(view, ctx.labels, ordered_lists, expected_total, msg)
    end
  end

  defp check_modal_new_target_counts(mode_slots, ordered_lists, slot_counts) do
    mode_slots
    |> Enum.zip(ordered_lists)
    |> Enum.reduce_while({:ok, []}, fn {%{mode_id: mid, slot_ids: slot_ids}, mode_labels},
                                       {:ok, acc} ->
      expected = Enum.sum(Enum.map(slot_ids, &Map.get(slot_counts, &1, 0)))

      if length(mode_labels) == expected do
        {:cont, {:ok, [mode_labels | acc]}}
      else
        {:halt,
         {:mismatch,
          "new_targets for mode #{mid} gave #{length(mode_labels)} target(s), expected #{expected}"}}
      end
    end)
    |> case do
      {:ok, rev_lists} -> {:ok, rev_lists |> Enum.reverse() |> List.flatten()}
      {:mismatch, _} = err -> err
    end
  end
end
