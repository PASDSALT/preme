defmodule Preme.Turn.Timing do
  @moduledoc """
  Sorcery-speed timing check shared by turn actions, casting plans, and special
  actions (CR 307.1, CR 305.1).

  Delegated via `Preme.Turn.sorcery_timing_check/2` and invoked directly by
  `Preme.Stack.CastPlans`. Validates turn-structure preconditions only (active
  player, main phase, empty stack); callers verify priority ownership
  separately.
  """

  alias Preme.GameState
  alias Preme.Zones

  @doc """
  Checks whether `player_id` currently satisfies sorcery-speed timing
  preconditions (CR 307.1): it is `player_id`'s turn, the game is in a main
  phase (`:precombat_main` or `:postcombat_main` with `step == nil`), and the
  stack is empty.

  Returns `:ok`, or one of:

    * `{:error, :sorcery_timing_not_active_player}`
    * `{:error, :sorcery_timing_not_main_phase}`
    * `{:error, :sorcery_timing_stack_not_empty}`
  """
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
