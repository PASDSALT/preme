defmodule Preme.GameState.Counters do
  @moduledoc """
  Monotonic identifier and timestamp counters stored on `%Preme.GameState{}.counters`.

  Incremented exclusively through the `allocate_*` helpers on `Preme.GameState`:

    * `next_object_id` — zone-scoped object identity; a new ID is allocated
      each time an object changes zones (CR 400.7).
    * `next_entity_id` — persistent internal card/token identity across zone
      changes; never exposed in player or spectator projections.
    * `next_timestamp` — monotonic layer ordering timestamp (CR 613.7).
    * `next_prompt_id` — identifier for `%Preme.Prompt{}` requests.
    * `next_trigger_id` — identifier for `%Preme.PendingTrigger{}` entries.
    * `next_effect_id` — identifier for floating continuous and replacement
      effects.
  """

  @typedoc "Next positive integer to allocate for each monotonic identifier stream."
  @type t :: %__MODULE__{
          next_object_id: pos_integer(),
          next_entity_id: pos_integer(),
          next_timestamp: pos_integer(),
          next_prompt_id: pos_integer(),
          next_trigger_id: pos_integer(),
          next_effect_id: pos_integer()
        }

  defstruct next_object_id: 1,
            next_entity_id: 1,
            next_timestamp: 1,
            next_prompt_id: 1,
            next_trigger_id: 1,
            next_effect_id: 1
end
