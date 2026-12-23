defmodule Preme.Combat.Combatant do
  @moduledoc """
  Shared live-combatant membership check (CR 506.4, CR 509, CR 510), used by
  `Preme.Combat.Blocks` and `Preme.Combat.Damage` to verify that a tracked
  attacker or blocker is still a creature on `:battlefield`.
  """

  @doc """
  Returns `true` if `oid` is currently on `:battlefield` in `state.objects`
  and has `:creature` in its calculated types in `chars_map`.
  """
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
