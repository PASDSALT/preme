defmodule Preme.Triggers.Occurrences do
  @moduledoc """
  CR 603.2c, 700.4. Alternatives can name the same occurrence, for
  example death and departure. Keep the largest multiplicity observed
  in any one arm, in order of first discovery. Repeated time counter
  removals within an arm must survive.
  """
  @type occurrence :: {subject :: term(), payload :: term()}

  @spec union([[occurrence()]]) :: [occurrence()]
  def union(arms) do
    Enum.reduce(arms, [], fn arm, seen -> seen ++ (arm -- seen) end)
  end
end
