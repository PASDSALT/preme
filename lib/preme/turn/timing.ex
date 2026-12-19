defmodule Preme.Turn.Timing do
  @moduledoc "Sorcery timing checks shared by casting plans and turn actions (CR 307.1)."
  alias Preme.GameState
  alias Preme.Zones

  def sorcery_timing_check(%GameState{} = state, player_id) do
    cond do
      state.active_player_id != player_id ->
        {:error, :sorcery_timing_not_active_player}

      state.phase not in [:precombat_main, :postcombat_main] or state.step != nil ->
        {:error, :sorcery_timing_not_main_phase}

      Zones.count(state, :stack) > 0 ->
        {:error, :sorcery_timing_stack_not_empty}

      true ->
        :ok
    end
  end
end
