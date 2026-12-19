defmodule Preme.Oracle.LiveLabels do
  @moduledoc """
  Resolves a scenario label through its stable entity ID to the current object
  in a projection. Callers provide a fresh view after each game transition.
  """

  def resolve_label(view, labels, label) do
    with {:ok, eid} <- Map.fetch(labels, label),
         {:ok, oid} <- Map.fetch(view.entity_to_object, eid) do
      {:ok, oid}
    else
      :error -> {:fail, "label #{inspect(label)} not found in live state"}
    end
  end

  def translate_label_list(view, labels, list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn lbl, {:ok, acc} ->
      case resolve_label(view, labels, lbl) do
        {:ok, oid} -> {:cont, {:ok, acc ++ [oid]}}
        {:fail, _} = f -> {:halt, f}
      end
    end)
  end
end
