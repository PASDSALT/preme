defmodule Preme.Oracle.LiveLabels do
  @moduledoc """
  Resolves scenario labels through their stable `entity_id` to live `object_id`
  values in an omniscient projection.

  Because zone changes assign fresh object IDs (CR 400.7), callers must supply a
  fresh projection after each game transition.
  """

  @doc """
  Looks up a single scenario `label` in `labels` and resolves its `entity_id`
  to the current `object_id` in `view`.

  Returns `{:ok, object_id}` or `{:fail, reason}` if the label is undefined or
  no longer maps to a live object in `view`.
  """
  def resolve_label(view, labels, label) do
    with {:ok, eid} <- Map.fetch(labels, label),
         {:ok, oid} <- Map.fetch(view.entity_to_object, eid) do
      {:ok, oid}
    else
      :error -> {:fail, "label #{inspect(label)} not found in live state"}
    end
  end

  @doc """
  Resolves a list of scenario labels in order via `resolve_label/3`.

  Returns `{:ok, object_ids}` or halts with the first `{:fail, reason}`.
  """
  def translate_label_list(view, labels, list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn lbl, {:ok, acc} ->
      case resolve_label(view, labels, lbl) do
        {:ok, oid} -> {:cont, {:ok, acc ++ [oid]}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end
end
