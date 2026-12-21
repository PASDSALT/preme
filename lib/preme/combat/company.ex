defmodule Preme.Combat.Company do
  @moduledoc "CR 506.5. Count distinct creatures across the whole declaration."
  @spec options(map(), MapSet.t()) :: map()
  def options(options, restricted) do
    case Enum.filter(options.candidates, &(&1 in restricted)) do
      [] -> options
      ids -> Map.put(options, :needs_company, ids)
    end
  end

  @spec validate(map(), MapSet.t(), atom()) :: :ok | {:error, {atom(), integer()}}
  # Count distinct declared creatures across the whole declaration.
  # A single creature assigned to multiple attackers still blocks alone.
  def validate(declaration, restricted, reason) when map_size(declaration) == 1 do
    [id] = Map.keys(declaration)
    if id in restricted, do: {:error, {reason, id}}, else: :ok
  end

  def validate(_, _, _), do: :ok
end
