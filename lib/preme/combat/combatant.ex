defmodule Preme.Combat.Combatant do
  @moduledoc "Shared battlefield membership for declaration and damage."
  @spec live?(Preme.GameState.t(), map(), integer()) :: boolean()
  def live?(state, chars_map, oid) do
    with {:ok, %{zone: :battlefield}} <- Map.fetch(state.objects, oid),
         {:ok, %{types: types}} <- Map.fetch(chars_map, oid) do
      :creature in types
    else
      _ -> false
    end
  end
end
