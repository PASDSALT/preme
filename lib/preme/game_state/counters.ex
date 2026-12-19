defmodule Preme.GameState.Counters do
  @moduledoc """
  Monotonic identifier and timestamp counters allocated by `%Preme.GameState{}`.
  """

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
