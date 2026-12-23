defmodule Preme.GameState.TurnSchedule do
  @moduledoc """
  Turn-structure scheduling flags and queued extra phases stored on
  `%Preme.GameState{}.turn_schedule` (CR 103.8a, CR 500.8, CR 514.3a).

  Managed by `Preme.Turn` and `Preme.EventPipeline` (and diffed by
  `Preme.Stack.UndoDiff` during CR 734.1 rollback):

    * `skip_first_draw?` — when `true`, the active player skips their Turn 1
      draw step in a two-player game (CR 103.8a/c); cleared once skipped or at
      end of turn.
    * `extra_cleanup?` — set when state-based actions occur or triggered
      abilities fire during a cleanup step, scheduling another cleanup step
      immediately afterward (CR 514.3a).
    * `extra_phases_after` — maps an anchor phase to a LIFO list of extra
      phases created to occur immediately after that phase (CR 500.8).
    * `pending_phase_queue` — remaining phases (including `:next_turn`) saved
      while draining extra phases so normal turn progression resumes afterward.
  """

  alias Preme.GameState

  @typedoc "Per-turn scheduling flags and extra-phase queues."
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
