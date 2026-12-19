defmodule Preme.ReplacementEffect do
  @moduledoc """
  A floating replacement or prevention effect created by a resolving spell or
  ability (CR 614.1, CR 615.1), such as "If that creature would die this turn,
  exile it instead" or "Prevent all combat damage that would be dealt to it this
  turn" (from `Pie.ReplacementEffect`, D16; patterns and modifications are closed
  data, never callbacks).

  Its affected objects are locked when it is created (CR 611.2c) and it stops
  applying to an object that changes zones (CR 400.7). `:until_end_of_turn`
  effects end in the cleanup step (CR 514.2).
  """

  alias Preme.ContinuousEffect
  alias Preme.GameObject
  alias Preme.Player

  @type t :: %__MODULE__{
          id: pos_integer() | nil,
          controller_id: Player.id(),
          source_object_id: GameObject.object_id() | nil,
          source_entity_id: GameObject.entity_id() | nil,
          source_name: String.t() | nil,
          line: pos_integer() | nil,
          text: String.t() | nil,
          kind: :replacement | :prevention,
          timestamp: pos_integer() | nil,
          duration: ContinuousEffect.duration(),
          affected_object_ids: MapSet.t(GameObject.object_id()) | nil,
          pattern: term(),
          modification: term(),
          remaining: pos_integer() | nil,
          one_shot?: boolean()
        }

  @enforce_keys [:controller_id, :pattern, :modification]
  defstruct [
    :id,
    :controller_id,
    :source_object_id,
    :source_entity_id,
    :source_name,
    :line,
    :text,
    :timestamp,
    :pattern,
    :modification,
    kind: :replacement,
    duration: :until_end_of_turn,
    affected_object_ids: nil,
    remaining: nil,
    one_shot?: false
  ]
end
