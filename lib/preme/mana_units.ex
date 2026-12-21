defmodule Preme.ManaUnits do
  @moduledoc """
  Check an exact recorded spend against a different history (CR 734.1).
  Counts include special units. After subtracting the allocation the pool
  must still cover every unspent special unit. Otherwise an ordinary unit
  has silently been replaced by a restricted, tagged or snow unit.
  """

  @spec remaining([map()], [map()], map()) :: {:ok, [map()]} | :error
  def remaining(units, spent, after_counts) do
    remaining = units -- spent

    if length(remaining) + length(spent) == length(units) and
         Enum.all?(Enum.frequencies_by(remaining, & &1.type), fn {type, n} ->
           Map.fetch!(after_counts, type) >= n
         end), do: {:ok, remaining}, else: :error
  end
end
