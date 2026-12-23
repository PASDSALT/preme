defmodule Preme.Oracle.TriggerOrder do
  @moduledoc """
  Translates scenario trigger ordering specifications into engine stacking
  order for `:order_triggers` prompts (CR 603.3b) on behalf of
  `Preme.Oracle.StepExecutor`.

  Explicit `trigger_order` entries list triggers top-of-stack first and consume
  one pending trigger instance at a time, while preserving the full initial
  batch to detect ambiguous event objects (`for_entity_id`) even after earlier
  entries match. When `trigger_order` is omitted for a single-ability batch,
  `order_from_trigger_targets/4` peeks at `trigger_targets` without consuming
  the choice pool so later targeting prompts still see their entries.
  """

  alias Preme.Oracle.ChoicePool

  @doc """
  Translates an explicit top-of-stack-first `trigger_order` list into the
  bottom-to-top trigger ID stacking order expected by `:order_triggers`
  (CR 603.3b).

  Each entry may be a bare source label or a map with `"trigger"` and optional
  `"from"`, `"line"`, and `"for"` keys. Disambiguates granted triggers by
  grantor line, breaks ties in favor of delayed own triggers (`line: nil`) when
  `"from"` and `"line"` are omitted, and fails when multiple pending abilities
  or distinct event objects remain ambiguous. Completeness against the full
  pending trigger set is checked by the engine.

  Returns `{:ok, trigger_ids}` or `{:fail, reason}`.
  """
  def translate_trigger_order(labels, triggers, order_list) when is_list(order_list) do
    res =
      Enum.reduce_while(order_list, {:ok, [], triggers}, fn entry,
                                                            {:ok, matched_ids, remaining} ->
        case match_trigger_order_entry(labels, remaining, triggers, entry) do
          {:ok, tid, rest} -> {:cont, {:ok, [tid | matched_ids], rest}}
          {:fail, _} = f -> {:halt, f}
        end
      end)

    case res do
      {:ok, rev_top_first_ids, _remaining} ->
        # `rev_top_first_ids` is already reversed (bottom-to-top)!
        {:ok, rev_top_first_ids}

      {:fail, _} = f ->
        f
    end
  end

  def translate_trigger_order(_labels, _triggers, other) do
    {:fail, "invalid trigger_order choice: #{inspect(other)}"}
  end

  # A `trigger_order` entry is either a bare source label or a map with `"trigger"` and
  # optional `"from"`, `"line"`, and `"for"` keys. Validated here as well as in
  # `Preflight` so malformed entries fail loudly even when invoked without preflight.
  defp match_trigger_order_entry(labels, remaining, all_triggers, lbl) when is_binary(lbl) do
    case Map.fetch(labels, lbl) do
      {:ok, eid} -> match_bare_trigger_order_eid(remaining, all_triggers, eid, lbl)
      :error -> {:fail, "unknown label in trigger_order: #{inspect(lbl)}"}
    end
  end

  defp match_trigger_order_entry(labels, remaining, all_triggers, %{} = entry) do
    with {:ok, norm} <- normalize_trigger_order_entry(entry),
         {:ok, eid} <- fetch_trigger_order_label(labels, norm.trigger, entry),
         {:ok, from_eid} <- fetch_optional_trigger_order_label(labels, norm.from, entry),
         {:ok, for_eid} <- fetch_optional_trigger_order_label(labels, norm.for_label, entry) do
      origin = trigger_order_origin_predicate(eid, from_eid, norm.line)

      if for_eid do
        match_trigger_order_with_for(remaining, entry, norm, origin, for_eid)
      else
        match_trigger_order_without_for(remaining, all_triggers, entry, norm, origin)
      end
    end
  end

  defp match_trigger_order_entry(_labels, _remaining, _all_triggers, other) do
    {:fail, "unsupported trigger_order entry: #{inspect(other)}"}
  end

  @trigger_order_keys ["trigger", "from", "line", "for"]

  defp normalize_trigger_order_entry(%{"trigger" => lbl} = entry) when is_binary(lbl) do
    if trigger_order_entry_valid?(entry) do
      {:ok, %{trigger: lbl, from: entry["from"], line: entry["line"], for_label: entry["for"]}}
    else
      {:fail, "unsupported trigger_order entry: #{inspect(entry)}"}
    end
  end

  defp normalize_trigger_order_entry(entry),
    do: {:fail, "unsupported trigger_order entry: #{inspect(entry)}"}

  defp trigger_order_entry_valid?(entry) do
    Map.keys(entry) -- @trigger_order_keys == [] and
      optional_trigger_order_string?(entry, "from") and
      optional_trigger_order_line?(entry, "line") and
      optional_trigger_order_string?(entry, "for")
  end

  defp optional_trigger_order_string?(entry, key),
    do: not Map.has_key?(entry, key) or is_binary(entry[key])

  defp optional_trigger_order_line?(entry, key),
    do: not Map.has_key?(entry, key) or (is_integer(entry[key]) and entry[key] >= 1)

  defp fetch_trigger_order_label(labels, lbl, entry) do
    case Map.fetch(labels, lbl) do
      {:ok, eid} -> {:ok, eid}
      :error -> {:fail, "unknown label in trigger_order: #{inspect(entry)}"}
    end
  end

  defp fetch_optional_trigger_order_label(_labels, nil, _entry), do: {:ok, nil}

  defp fetch_optional_trigger_order_label(labels, lbl, entry),
    do: fetch_trigger_order_label(labels, lbl, entry)

  # `for` names the event object referenced by this trigger instance, so it must match
  # an instance carrying that `for_entity_id`; failing to match reports an explicit error
  # rather than falling back to another instance.
  defp match_trigger_order_with_for(remaining, entry, norm, origin_pred, for_eid) do
    pred = fn t -> origin_pred.(t) and Map.get(t, :for_entity_id) == for_eid end

    matches = Enum.filter(remaining, pred)
    delayed_tiebreak? = is_nil(norm.from) and is_nil(norm.line)

    case resolve_trigger_order_sig(matches, delayed_tiebreak?) do
      {:ok, sig} ->
        pop_matching_trigger(
          remaining,
          fn t -> pred.(t) and trigger_order_line_sig(t) == sig end,
          entry
        )

      :ambiguous_lines when is_nil(norm.line) ->
        {:fail,
         "ambiguous trigger_order entry #{inspect(entry)}: multiple distinct triggered abilities pending"}

      :ambiguous_lines ->
        pop_matching_trigger(remaining, pred, entry)

      :none ->
        unmatched_trigger_order_with_for_error(remaining, origin_pred, entry)
    end
  end

  defp unmatched_trigger_order_with_for_error(remaining, origin_pred, entry) do
    if Enum.any?(remaining, &origin_pred_and_no_event_object?(&1, origin_pred)) do
      {:fail,
       "trigger_order entry #{inspect(entry)} specifies `for`, but matching trigger does not refer to an event object"}
    else
      {:fail, "trigger_order entry #{inspect(entry)} did not match any pending trigger"}
    end
  end

  # An entry without `for` cannot disambiguate instances of the same ability whose trigger
  # events name different objects; once the ability signature is resolved from `remaining`,
  # the event-object ambiguity check runs over every pending instance of `(source, sig)` in
  # `all_triggers`, not only the unconsumed remainder, without conflating distinct abilities.
  defp match_trigger_order_without_for(remaining, all_triggers, entry, norm, origin_pred) do
    matches = Enum.filter(remaining, origin_pred)
    delayed_tiebreak? = is_nil(norm.from) and is_nil(norm.line)

    case resolve_trigger_order_sig(matches, delayed_tiebreak?) do
      {:ok, sig} ->
        sig_pred = fn t -> origin_pred.(t) and trigger_order_line_sig(t) == sig end
        pop_unambiguous_event_object_trigger(remaining, all_triggers, sig_pred, entry)

      :ambiguous_lines when is_nil(norm.line) ->
        {:fail,
         "ambiguous trigger_order entry #{inspect(entry)}: multiple distinct triggered abilities pending"}

      :ambiguous_lines ->
        pop_unambiguous_event_object_trigger(remaining, all_triggers, origin_pred, entry)

      :none ->
        pop_matching_trigger(remaining, origin_pred, entry)
    end
  end

  defp origin_pred_and_no_event_object?(t, origin_pred),
    do: origin_pred.(t) and is_nil(Map.get(t, :for_entity_id))

  defp trigger_order_line_sig(t),
    do: {Map.get(t, :from_entity_id), Map.get(t, :from_line), Map.get(t, :line)}

  # Resolves the single `{from_entity_id, from_line, line}` ability signature an entry
  # targets from `matches` (in `remaining`). When multiple signatures remain and the entry
  # names an own trigger with no `line`, a delayed own trigger (`{nil, nil, nil}`) wins
  # because delayed triggers carry no source line number.
  defp resolve_trigger_order_sig(matches, allow_delayed_tiebreak?) do
    case matches |> Enum.map(&trigger_order_line_sig/1) |> Enum.uniq() do
      [] -> :none
      [only_sig] -> {:ok, only_sig}
      sigs -> resolve_ambiguous_trigger_sigs(sigs, allow_delayed_tiebreak?)
    end
  end

  defp resolve_ambiguous_trigger_sigs(sigs, true) do
    if Enum.member?(sigs, {nil, nil, nil}), do: {:ok, {nil, nil, nil}}, else: :ambiguous_lines
  end

  defp resolve_ambiguous_trigger_sigs(_sigs, false), do: :ambiguous_lines

  defp pop_unambiguous_event_object_trigger(remaining, all_triggers, pred, desc) do
    if ambiguous_for_entity_ids?(Enum.filter(all_triggers, pred)) do
      pop_unlabeled_event_object_trigger(remaining, pred, desc)
    else
      pop_matching_trigger(remaining, pred, desc)
    end
  end

  defp pop_unlabeled_event_object_trigger(remaining, pred, desc) do
    nil_pred = fn t -> pred.(t) and is_nil(Map.get(t, :for_entity_id)) end

    if Enum.any?(remaining, nil_pred) do
      pop_matching_trigger(remaining, nil_pred, desc)
    else
      {:fail, ambiguous_event_object_msg(desc)}
    end
  end

  defp ambiguous_event_object_msg(lbl) when is_binary(lbl) do
    "ambiguous bare label #{inspect(lbl)} in trigger_order: multiple instances naming different event objects pending; specify `for`"
  end

  defp ambiguous_event_object_msg(entry) do
    "ambiguous trigger_order entry #{inspect(entry)}: multiple instances naming different event objects pending; specify `for`"
  end

  # A granted ability is addressed by its grantor's line, even for self-grants.
  defp trigger_order_origin_predicate(eid, from_eid, line) do
    field = if is_nil(from_eid), do: :line, else: :from_line

    fn trigger ->
      trigger.source_entity_id == eid and Map.get(trigger, :from_entity_id) == from_eid and
        (is_nil(line) or Map.get(trigger, field) == line)
    end
  end

  defp match_bare_trigger_order_eid(remaining, all_triggers, eid, lbl) do
    own_pred = fn t -> t.source_entity_id == eid and is_nil(Map.get(t, :from_entity_id)) end
    matches = trigger_order_source_candidates(remaining, eid, own_pred)

    # A bare label cannot disambiguate instances of one ability whose trigger events name
    # different objects; once the ability signature is resolved from `remaining`, check
    # event-object ambiguity across all pending instances of `(source, sig)` in
    # `all_triggers` (covering own and granted triggers without conflating a delayed
    # `line: nil` trigger with the source's numbered lines).
    case resolve_trigger_order_sig(matches, true) do
      {:ok, sig} ->
        sig_pred = fn t -> t.source_entity_id == eid and trigger_order_line_sig(t) == sig end
        pop_unambiguous_event_object_trigger(remaining, all_triggers, sig_pred, lbl)

      :ambiguous_lines ->
        {:fail,
         "ambiguous bare label #{inspect(lbl)} in trigger_order: multiple distinct triggered abilities pending"}

      :none ->
        {:fail, "trigger_order entry #{inspect(lbl)} did not match any pending trigger"}
    end
  end

  # Own (ungranted) instances of the source when there are any, else every instance of the
  # source, so a granted trigger's label still resolves once its own triggers are gone.
  defp trigger_order_source_candidates(triggers, eid, own_pred) do
    own = Enum.filter(triggers, own_pred)

    if own != [],
      do: own,
      else: Enum.filter(triggers, &(&1.source_entity_id == eid))
  end

  # Returns true when an entry omitting `for` cannot stand for a trigger instance that
  # carries a non-nil `for_entity_id`: either two or more distinct labelable event objects
  # exist in the ability's pending batch, or a labelable instance shares the batch with an
  # unlabelable (`for_entity_id: nil`) instance (such as a spell alongside a stack ability
  # targeting a permanent with ward). When every instance has `for_entity_id: nil`, `for`
  # can never match any of them, so omitting `for` is permitted.
  defp ambiguous_for_entity_ids?(matches) do
    non_nil =
      matches
      |> Enum.map(&Map.get(&1, :for_entity_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    length(non_nil) > 1 or
      (non_nil != [] and Enum.any?(matches, &is_nil(Map.get(&1, :for_entity_id))))
  end

  defp pop_matching_trigger(triggers, pred, desc) do
    case Enum.find_index(triggers, pred) do
      nil ->
        {:fail, "trigger_order entry #{inspect(desc)} did not match any pending trigger"}

      idx ->
        t = Enum.at(triggers, idx)
        {:ok, t.id, List.delete_at(triggers, idx)}
    end
  end

  @doc """
  Infers trigger stacking order by peeking at `pid`'s legal `trigger_targets`
  in `pool` without consuming them, when `trigger_order` was omitted.

  Applies only when every pending trigger in `triggers` originates from the
  same `(source_entity_id, line, from_entity_id, from_line)` ability and the
  number of matching `trigger_targets` entries equals `length(triggers)`. When
  instances name distinct event objects (`for_entity_id`), derives bottom-to-top
  order from each entry's `"for"` label; otherwise keeps the engine's order
  after verifying any present `"for"` labels match pending instances.

  Returns `{:ok, trigger_ids}`, `{:fail, reason}`, or `false` if no order can
  be inferred.
  """
  def order_from_trigger_targets([first | rest] = triggers, pool, pid, labels)
      when rest != [] do
    first_from_eid = Map.get(first, :from_entity_id)
    first_from_line = Map.get(first, :from_line)

    same_instance? =
      Enum.all?(rest, fn t ->
        t.source_entity_id == first.source_entity_id and t.line == first.line and
          Map.get(t, :from_entity_id) == first_from_eid and
          Map.get(t, :from_line) == first_from_line
      end)

    entries =
      case ChoicePool.peek_legal(pool, pid, "trigger_targets") do
        {:ok, entries} when is_list(entries) -> tt_origin_entries(entries, labels, first)
        _ -> []
      end

    with true <- same_instance?,
         true <- length(entries) == length(triggers),
         {:ok, ids} <- order_ids_from_tt_entries(triggers, entries, labels) do
      {:ok, ids}
    else
      {:fail, _} = f -> f
      _ -> false
    end
  end

  def order_from_trigger_targets(_, _, _, _), do: false

  defp order_ids_from_tt_entries(triggers, entries, labels) do
    if ambiguous_for_entity_ids?(triggers) do
      # Without `for` for every labelable instance, `trigger_targets` does not say which
      # instance goes where: `false` fails the scenario as an unanswered `order_triggers`.
      order_ids_by_for(triggers, entries, labels)
    else
      with :ok <- verify_tt_for_keys(triggers, entries, labels) do
        {:ok, Enum.map(triggers, &Map.get(&1, :id))}
      end
    end
  end

  # Entries list top-of-stack first and the answer is bottom-to-top, so walk the entries
  # top-first and prepend each matched instance's id, exactly as `translate_trigger_order/3`
  # does for an explicit `trigger_order`; each `for` must resolve to a distinct instance.
  defp order_ids_by_for(triggers, entries, labels) do
    entries
    |> Enum.reduce_while({:ok, [], triggers}, fn entry, {:ok, acc, remaining} ->
      match_order_entry_by_for(entry, remaining, labels, acc)
    end)
    |> case do
      {:ok, ids, []} -> {:ok, ids}
      {:ok, _ids, _remaining} -> false
      {:fail, _} = f -> f
      false -> false
    end
  end

  defp match_order_entry_by_for(entry, remaining, labels, acc) do
    case Map.fetch(entry, "for") do
      {:ok, for_lbl} when is_binary(for_lbl) ->
        pop_trigger_by_for_label(entry, remaining, labels, for_lbl, acc)

      :error ->
        pop_unlabeled_tt_trigger(remaining, acc)

      {:ok, other} ->
        {:halt, {:fail, "unsupported trigger_targets.for: #{inspect(other)}"}}
    end
  end

  defp pop_unlabeled_tt_trigger(remaining, acc) do
    case Enum.find(remaining, &is_nil(Map.get(&1, :for_entity_id))) do
      nil ->
        {:halt, false}

      trigger ->
        {:cont, {:ok, [Map.get(trigger, :id) | acc], List.delete(remaining, trigger)}}
    end
  end

  defp pop_trigger_by_for_label(entry, remaining, labels, for_lbl, acc) do
    case Map.fetch(labels, for_lbl) do
      {:ok, for_eid} ->
        pop_trigger_by_for_eid(entry, remaining, for_eid, acc)

      :error ->
        {:halt, {:fail, "unknown label in trigger_targets: #{inspect(for_lbl)}"}}
    end
  end

  defp pop_trigger_by_for_eid(entry, remaining, for_eid, acc) do
    case Enum.find(remaining, &(Map.get(&1, :for_entity_id) == for_eid)) do
      nil ->
        {:halt,
         {:fail,
          "trigger_targets entry #{inspect(entry)} names an object no pending trigger instance names"}}

      trigger ->
        {:cont, {:ok, [Map.get(trigger, :id) | acc], List.delete(remaining, trigger)}}
    end
  end

  defp verify_tt_for_keys(triggers, entries, labels) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      verify_tt_for_entry(triggers, entry, labels)
    end)
  end

  defp verify_tt_for_entry(triggers, entry, labels) do
    case Map.fetch(entry, "for") do
      {:ok, for_lbl} when is_binary(for_lbl) ->
        verify_tt_for_value(triggers, entry, labels, for_lbl)

      :error ->
        {:cont, :ok}

      {:ok, _other} ->
        {:halt, {:fail, "unsupported trigger_targets entry: #{inspect(entry)}"}}
    end
  end

  defp verify_tt_for_value(triggers, entry, labels, for_lbl) do
    if Enum.all?(triggers, &is_nil(Map.get(&1, :for_entity_id))) do
      {:halt,
       {:fail,
        "trigger_targets entry #{inspect(entry)} specifies `for`, but the trigger does not refer to an event object"}}
    else
      verify_tt_for_label(triggers, entry, labels, for_lbl)
    end
  end

  defp verify_tt_for_label(triggers, entry, labels, for_lbl) do
    case Map.fetch(labels, for_lbl) do
      {:ok, for_eid} ->
        if Enum.any?(triggers, &(Map.get(&1, :for_entity_id) == for_eid)) do
          {:cont, :ok}
        else
          {:halt,
           {:fail,
            "trigger_targets entry #{inspect(entry)} names an object no pending trigger instance names"}}
        end

      :error ->
        {:halt, {:fail, "unknown label in trigger_targets: #{inspect(for_lbl)}"}}
    end
  end

  defp tt_origin_entries(entries, labels, first) do
    first_from_eid = Map.get(first, :from_entity_id)
    first_from_line = Map.get(first, :from_line)
    first_line = first.line

    Enum.filter(entries, fn entry ->
      case Map.fetch(entry, "trigger") do
        {:ok, lbl} when is_binary(lbl) ->
          not is_nil(first.source_entity_id) and
            Map.fetch(labels, lbl) == {:ok, first.source_entity_id} and
            tt_from_line_matches?(entry, labels, first_from_eid, first_from_line, first_line)

        _ ->
          false
      end
    end)
  end

  # An entry's `"from"` must name the instance's grantor (or be absent for an ungranted
  # instance), and its `"line"` refers to the grantor's line when `"from"` is present or
  # the source's own line otherwise, mirroring `Preme.Oracle.ChoicePool`'s origin match.
  defp tt_from_line_matches?(entry, labels, first_from_eid, first_from_line, first_line) do
    from_matched? =
      case Map.fetch(entry, "from") do
        {:ok, from_lbl} when is_binary(from_lbl) ->
          not is_nil(first_from_eid) and Map.fetch(labels, from_lbl) == {:ok, first_from_eid}

        {:ok, _other} ->
          false

        :error ->
          is_nil(first_from_eid)
      end

    if from_matched? do
      tt_entry_line_ok?(entry, first_from_line, first_line)
    else
      false
    end
  end

  defp tt_entry_line_ok?(entry, first_from_line, first_line) do
    case Map.fetch(entry, "line") do
      {:ok, line} when is_integer(line) ->
        if is_nil(Map.get(entry, "from")), do: line == first_line, else: line == first_from_line

      {:ok, _other} ->
        false

      :error ->
        true
    end
  end
end
