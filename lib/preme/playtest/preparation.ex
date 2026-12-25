defmodule Preme.Playtest.Preparation do
  @moduledoc false

  # Only explicitly installed host functions see state. Never include their
  # exceptions, return values or context in diagnostics.
  def run(hooks, state, pid, prompt, ctx, exclusion) do
    case Map.fetch(hooks, pid) do
      :error ->
        {:ok, prompt, :decide, :none, exclusion}

      {:ok, hook} ->
        with {:ok, host_ctx} <- host_context(ctx, exclusion),
             %{prompt: offer, disposition: mode, forced_answer: answer, reason: reason} <-
               hook.(state, pid, prompt, host_ctx),
             true <- Map.delete(offer, :payment_bounds) === prompt,
             true <- valid?(mode, answer, reason),
             bounds when is_map(bounds) <- Map.get(offer, :payment_bounds, %{}),
             nil <- bounds[:error],
             true <- valid_bounds?(bounds, prompt.kind),
             true <- Map.get(bounds, :prompt_id, prompt.id) === prompt.id,
             oid when is_nil(oid) or is_integer(oid) <-
               Map.get(bounds, :manland_exclude_oid, exclusion),
             true <- is_nil(exclusion) or oid === exclusion do
          {:ok, offer, mode, answer, oid}
        else
          _ -> :error
        end
    end
  catch
    _, _ -> :error
  end

  defp host_context(ctx, nil), do: {:ok, ctx}

  defp host_context(ctx, oid) do
    if ctx[:manland_exclude_oid] in [nil, oid], do: {:ok, Map.put(ctx, :manland_exclude_oid, oid)}
  end

  defp valid_bounds?(bounds, _) when map_size(bounds) == 0, do: true
  defp valid_bounds?(%{kind: :pay_optional_x}, :pay_optional_cost), do: true
  defp valid_bounds?(%{kind: kind}, kind), do: true
  defp valid_bounds?(_, _), do: false

  defp valid?(:decide, :none, nil), do: true

  defp valid?(mode, {:ok, _}, reason) when mode in [:engine_forced, :strategic_shortcut],
    do: is_atom(reason) and not is_nil(reason)

  defp valid?(_, _, _), do: false
end
