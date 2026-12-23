defmodule Preme.Oracle.Bind do
  @moduledoc """
  Evaluates scenario label bindings (`expect.bind` and `expect.bind_any`) and
  `choose` matcher entries against unlabeled objects in the omniscient
  projection.

  Called by the expectation checker and step executor to bind newly created or
  previously unlabeled cards, tokens, emblems, and copies to scenario labels
  (`%{label => entity_id}`).
  """

  # Label bindings may match cards, tokens, emblems, and copies that are not yet labeled.
  @bindable_kinds [:card, :token, :emblem, :copy]

  @doc """
  Evaluates `"bind"` (exact single match) and `"bind_any"` (one or more matches,
  selecting the lowest `object_id`) entries from `expect` in deterministic order.

  `"bind"` entries run before `"bind_any"` entries, each sorted alphabetically by
  label name. The updated `labels` map is threaded across entries so a label name
  cannot be redefined and the same entity cannot be bound twice; matcher
  predicates evaluate against the pre-bind `labels` snapshot via
  `check_obj_key_fn`.

  Returns `{:ok, updated_labels}` or `{:fail, reason}`.
  """
  @spec apply_binds(
          term(),
          map(),
          map(),
          map(),
          map(),
          (term(), map(), String.t(), map(), String.t(), term(), map(), map() ->
             :ok | {:fail, String.t()})
        ) :: {:ok, map()} | {:fail, String.t()}
  def apply_binds(state, view, expect, labels, shown_to, check_obj_key_fn) do
    entries =
      extract_bind_entries(expect, "bind", :exact) ++
        extract_bind_entries(expect, "bind_any", :any)

    bctx = %{
      state: state,
      view: view,
      pre_labels: labels,
      shown_to: shown_to,
      check_fn: check_obj_key_fn
    }

    Enum.reduce_while(entries, {:ok, labels}, fn {mode, label, matcher}, {:ok, acc_labels} ->
      case bind_one(bctx, mode, label, matcher, acc_labels) do
        {:ok, next_labels} -> {:cont, {:ok, next_labels}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end

  defp extract_bind_entries(expect, key, mode) do
    case Map.fetch(expect, key) do
      {:ok, map} when is_map(map) ->
        map
        |> Map.keys()
        |> Enum.sort()
        |> Enum.map(fn lbl -> {mode, lbl, Map.fetch!(map, lbl)} end)

      _ ->
        []
    end
  end

  defp bind_one(bctx, mode, label, matcher, acc_labels) when is_map(matcher) do
    if Map.has_key?(acc_labels, label) do
      {:fail, "#{mode_name(mode)} #{label}: label already defined"}
    else
      matches = find_bind_matches(bctx, label, matcher, acc_labels)
      resolve_bind_match(mode, label, matches, acc_labels)
    end
  end

  defp bind_one(_bctx, mode, label, matcher, _acc_labels) do
    {:fail, "#{mode_name(mode)} #{label}: invalid matcher #{inspect(matcher)}"}
  end

  defp find_bind_matches(bctx, label, matcher, acc_labels) do
    labeled_eids = MapSet.new(Map.values(acc_labels))

    bctx.view.objects
    |> Map.values()
    |> Enum.sort_by(& &1.object_id)
    |> Enum.filter(fn obj ->
      bindable_unlabeled?(obj, labeled_eids) and
        object_matches?(
          bctx.state,
          bctx.view,
          label,
          obj,
          matcher,
          bctx.pre_labels,
          bctx.shown_to,
          bctx.check_fn
        )
    end)
  end

  defp bindable_unlabeled?(obj, labeled_eids) do
    obj.kind in @bindable_kinds and
      not is_nil(obj.entity_id) and
      not MapSet.member?(labeled_eids, obj.entity_id)
  end

  defp resolve_bind_match(:exact, label, [single], labels),
    do: {:ok, Map.put(labels, label, single.entity_id)}

  defp resolve_bind_match(:exact, label, [], _labels),
    do: {:fail, "bind #{label}: matched 0 unlabeled objects"}

  defp resolve_bind_match(:exact, label, many, _labels),
    do: {:fail, "bind #{label}: matched #{length(many)} objects (expected exactly 1)"}

  defp resolve_bind_match(:any, label, [first | _], labels),
    do: {:ok, Map.put(labels, label, first.entity_id)}

  defp resolve_bind_match(:any, label, [], _labels),
    do: {:fail, "bind_any #{label}: matched 0 unlabeled objects"}

  @doc """
  Returns the object IDs from `oids` that are currently unlabeled (their
  `entity_id` is absent from `labels`) and satisfy every key/value predicate in
  `matcher` via `check_obj_key_fn`.

  Used for `choose: [{ match: {...} }]` entries, preserving the order of `oids`.
  """
  @spec matching_unlabeled(term(), map(), map(), map(), [term()], function(), map()) :: [term()]
  def matching_unlabeled(state, view, matcher, labels, oids, check_obj_key_fn, shown_to \\ %{})
      when is_map(matcher) do
    labeled_eids = MapSet.new(Map.values(labels))

    oids
    |> Enum.map(&Map.get(view.objects, &1))
    |> Enum.filter(fn obj ->
      obj != nil and not is_nil(obj.entity_id) and not MapSet.member?(labeled_eids, obj.entity_id) and
        object_matches?(state, view, "choose", obj, matcher, labels, shown_to, check_obj_key_fn)
    end)
    |> Enum.map(& &1.object_id)
  end

  defp object_matches?(state, view, label, obj, matcher, labels, shown_to, check_obj_key_fn) do
    Enum.all?(matcher, fn {k, v} ->
      check_obj_key_fn.(state, view, label, obj, k, v, labels, shown_to) == :ok
    end)
  end

  defp mode_name(:exact), do: "bind"
  defp mode_name(:any), do: "bind_any"
end
