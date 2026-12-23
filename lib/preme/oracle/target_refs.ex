defmodule Preme.Oracle.TargetRefs do
  @moduledoc """
  Translates scenario target references into engine target refs
  (`{:player, pid}` or `{:object, object_id}`).

  Supports player names (`"alice"`, `"bob"`), live object labels, spell stack
  references (`%{"spell" => label}`), activated ability stack references
  (`%{"ability" => label, "line" => n}` with optional `"from"`), and triggered
  ability stack references (`%{"trigger" => label}` with optional `"line"` and
  `"from"`). Used by `Preme.Oracle.StepExecutor`, `Preme.Oracle.NewTargets`,
  `Preme.Oracle.TargetDivision`, and `Preme.Oracle.TriggerAnswers`.
  """

  import Preme.Oracle.LiveLabels, only: [resolve_label: 3]

  @player_map %{"alice" => :alice, "bob" => :bob}

  @doc """
  Translates a list of scenario target references in order against `view` and
  `labels`.

  ## Options

    * `:allow_missing_stack?` — when `true` (default `false`), an activated or
      triggered ability reference not currently on the stack returns
      `{:not_on_stack, reason}` instead of `{:fail, reason}`, allowing callers
      to handle missing-stack illegal-action probes distinctly.

  Returns `{:ok, refs}`, `{:not_on_stack, reason}`, or `{:fail, reason}`.
  """
  def list(view, labels, list, opts \\ []) when is_list(list) do
    allow_missing_stack? = Keyword.get(opts, :allow_missing_stack?, false)

    Enum.reduce_while(
      list,
      {:ok, []},
      &translate_target_list_step(&1, &2, view, labels, allow_missing_stack?)
    )
  end

  defp translate_target_list_step(item, {:ok, acc}, view, labels, allow_missing_stack?) do
    case do_translate_target_ref(view, labels, item) do
      {:ok, ref} ->
        {:cont, {:ok, acc ++ [ref]}}

      {:not_on_stack, msg} when allow_missing_stack? ->
        {:halt, {:not_on_stack, msg}}

      {:not_on_stack, msg} ->
        {:halt, {:fail, msg}}

      {:fail, _} = f ->
        {:halt, f}
    end
  end

  @doc """
  Translates a single scenario target reference into `{:player, pid}` or
  `{:object, object_id}`.

  Missing stack targets are returned as `{:fail, reason}`.
  """
  def one(view, labels, item) do
    case do_translate_target_ref(view, labels, item) do
      {:not_on_stack, msg} -> {:fail, msg}
      other -> other
    end
  end

  defp do_translate_target_ref(_view, _labels, p_str) when p_str in ["alice", "bob"] do
    {:ok, {:player, Map.fetch!(@player_map, p_str)}}
  end

  defp do_translate_target_ref(view, labels, lbl) when is_binary(lbl) do
    case resolve_label(view, labels, lbl) do
      {:ok, oid} -> {:ok, {:object, oid}}
      {:fail, _} = f -> f
    end
  end

  defp do_translate_target_ref(view, labels, %{"spell" => lbl} = ref)
       when is_binary(lbl) and map_size(ref) == 1 do
    case resolve_label(view, labels, lbl) do
      {:ok, oid} ->
        case Map.get(view.objects, oid) do
          %{zone: :stack, stack_data: %{kind: :spell}} ->
            {:ok, {:object, oid}}

          _ ->
            {:fail, "spell target #{inspect(lbl)} is not a spell on the stack"}
        end

      {:fail, _} = f ->
        f
    end
  end

  defp do_translate_target_ref(
         view,
         labels,
         %{"ability" => lbl, "from" => from_lbl, "line" => line} = ref
       )
       when is_binary(lbl) and is_binary(from_lbl) and is_integer(line) and map_size(ref) == 3 do
    find_stack_object_target(view, labels, lbl, :ability, line, from_lbl)
  end

  defp do_translate_target_ref(view, labels, %{"ability" => lbl, "line" => line} = ref)
       when is_binary(lbl) and is_integer(line) and map_size(ref) == 2 do
    find_stack_object_target(view, labels, lbl, :ability, line, nil)
  end

  defp do_translate_target_ref(view, labels, %{"trigger" => lbl} = ref) when is_binary(lbl) do
    allowed_keys = ["trigger", "line", "from"]
    line = Map.get(ref, "line")
    from_lbl = Map.get(ref, "from")

    cond do
      Map.keys(ref) -- allowed_keys != [] ->
        {:fail, "unsupported target ref: #{inspect(ref)}"}

      not (is_nil(line) or (is_integer(line) and line >= 1)) ->
        {:fail, "unsupported target ref: #{inspect(ref)}"}

      not (is_nil(from_lbl) or is_binary(from_lbl)) ->
        {:fail, "unsupported target ref: #{inspect(ref)}"}

      true ->
        find_stack_object_target(view, labels, lbl, :triggered_ability, line, from_lbl)
    end
  end

  defp do_translate_target_ref(_view, _labels, other) do
    {:fail, "unsupported target ref: #{inspect(other)}"}
  end

  defp find_stack_object_target(view, labels, lbl, stack_kind, expected_line, from_lbl) do
    with {:ok, eid} <- fetch_stack_target_label(labels, lbl),
         {:ok, from_eid} <- fetch_optional_from_label(labels, from_lbl) do
      matches =
        Enum.filter(
          view.stack,
          &stack_object_matches_target?(view, &1, stack_kind, eid, from_eid, expected_line)
        )

      resolve_stack_target_matches(matches, stack_kind, {lbl, from_lbl, expected_line})
    end
  end

  defp stack_object_matches_target?(view, oid, stack_kind, eid, from_eid, expected_line) do
    case Map.get(view.objects, oid) do
      %{stack_data: %{kind: ^stack_kind, source_entity_id: ^eid} = sd} ->
        stack_data_origin_matches?(sd, from_eid, expected_line)

      _ ->
        false
    end
  end

  # A granted stack ability matches by grantor (`from_entity_id`) and grantor line.
  # An ungranted ability with an explicit line rejects granted entries, while a bare
  # `%{trigger: lbl}` with neither `from` nor `line` matches any trigger from that source.
  defp stack_data_origin_matches?(sd, from_eid, expected_line) when not is_nil(from_eid) do
    Map.get(sd, :from_entity_id) == from_eid and
      (is_nil(expected_line) or Map.get(sd, :from_line) == expected_line)
  end

  defp stack_data_origin_matches?(sd, nil, expected_line) when not is_nil(expected_line) do
    is_nil(Map.get(sd, :from_entity_id)) and Map.get(sd, :line) == expected_line
  end

  defp stack_data_origin_matches?(_sd, nil, nil), do: true

  defp resolve_stack_target_matches([oid], _stack_kind, _desc), do: {:ok, {:object, oid}}

  defp resolve_stack_target_matches([], stack_kind, desc),
    do: {:not_on_stack, "stack #{stack_kind} target #{inspect(desc)} not found on stack"}

  defp resolve_stack_target_matches(matches, stack_kind, desc) do
    {:fail,
     "ambiguous stack #{stack_kind} target #{inspect(desc)} matched #{length(matches)} objects"}
  end

  defp fetch_stack_target_label(labels, lbl) do
    case Map.fetch(labels, lbl) do
      {:ok, eid} -> {:ok, eid}
      :error -> {:fail, "label #{inspect(lbl)} not found for stack target"}
    end
  end

  defp fetch_optional_from_label(_labels, nil), do: {:ok, nil}

  defp fetch_optional_from_label(labels, from_lbl) do
    case Map.fetch(labels, from_lbl) do
      {:ok, from_eid} -> {:ok, from_eid}
      :error -> {:fail, "from label #{inspect(from_lbl)} not found for stack target"}
    end
  end
end
