defmodule Preme.GameState.TurnSchedule do
  @moduledoc """
  Turn-structure scheduling flags and queued extra phases (CR 103.8a, CR 500.8,
  CR 514.3a), stored on `%Preme.GameState{}`.
  """

  alias Preme.GameState

  @type t :: %__MODULE__{
          skip_first_draw?: boolean(),
          extra_cleanup?: boolean(),
          extra_phases_after: %{optional(GameState.phase()) => [GameState.phase()]},
          pending_phase_queue: [GameState.phase() | :next_turn]
        }

  defstruct skip_first_draw?: false,
            extra_cleanup?: false,
            extra_phases_after: %{},
            pending_phase_queue: []
end
