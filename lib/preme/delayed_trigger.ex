defmodule Preme.DelayedTrigger do
  @moduledoc """
  A delayed triggered ability (CR 603.7), from `Pie.DelayedTrigger` (D16).

  It exists only once the spell or ability that creates it has resolved (CR 603.7a).
  Its source and controller are those of the creating spell or ability (CR 603.7d–e),
  so the stack names it by `source_entity_id` even after its source left. It triggers
  only once (`once?`, CR 603.7b).

  Events:
    * `:cast_spell` — "When you next cast an instant or sorcery spell this turn"
      (`filter` is the spell; the caster must be the controller).
    * `{:mana_spent, tag}` — "When that mana is spent to cast ..." (CR 106.6a: one per
      unit of mana). It is removed once its mana leaves the pool without triggering.

  `expires: :end_of_turn` delayed triggers expire during cleanup of the
  first eligible turn (the current turn unless deferred by `min_turn`).
  """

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
          event:
            :cast_spell
            | {:mana_spent, term()}
            | {:step_begins, :upkeep | :end_of_combat | :end_step | :cleanup}
            | :dies,
          filter: term(),
          targets: list(),
          effect: term(),
          tracked_object_ids: [GameObject.object_id()],
          x_value: non_neg_integer() | nil,
          min_turn: pos_integer() | nil,
          once?: boolean(),
          expires: :end_of_turn | :never
        }

  @enforce_keys [:controller_id, :event, :effect]
  defstruct [
    :id,
    :controller_id,
    :source_object_id,
    :source_entity_id,
    :source_name,
    :line,
    :text,
    :event,
    :effect,
    :x_value,
    :min_turn,
    filter: :any,
    targets: [],
    tracked_object_ids: [],
    once?: true,
    expires: :never
  ]
end
