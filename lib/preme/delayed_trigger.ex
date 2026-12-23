defmodule Preme.DelayedTrigger do
  @moduledoc """
  A delayed triggered ability registered in `state.delayed_triggers` (CR 603.7).

  Created when the spell or ability that sets it up resolves (CR 603.7a) and
  matched against subsequent events by `Preme.Triggers.Delayed`. Its source and
  controller are those of the creating spell or ability (CR 603.7d–e), so the
  stack identifies it by `source_entity_id` even after the source leaves its zone.

  ## Supported events

    * `:cast_spell` — triggers when `controller_id` next casts a spell matching
      `filter` (copies are not cast per CR 707.10).
    * `{:mana_spent, tag}` — triggers when a tagged mana unit is spent to cast a
      spell matching `filter` (CR 106.6a: one registration per tagged unit;
      removed once spent on a non-matching action or emptied from the pool).
    * `{:step_begins, step}` — triggers at the beginning of a matching `:upkeep`,
      `:end_of_combat`, `:end_step`, or `:cleanup` step whose active player matches
      `filter` and whose turn number is at least `min_turn` (if set).
    * `:dies` — triggers when a permanent in `tracked_object_ids` dies (CR 400.7e)
      or, when `tracked_object_ids` is empty, when any dying permanent's LKI matches
      `filter`.

  ## Lifetime

  With `once?: true` (the default, CR 603.7b), the trigger is removed the first
  time it fires; with `once?: false`, it stays registered until it expires.
  `expires: :end_of_turn` delayed triggers are cleared during cleanup of the
  first eligible turn (the current turn unless deferred by `min_turn`).
  """

  alias Preme.GameObject
  alias Preme.Player

  @typedoc """
  A registered delayed triggered ability (CR 603.7).

  * `:id` — unique positive identifier assigned on registration (`nil` before
    registration).
  * `:controller_id` — player who controlled the creating spell or ability
    (CR 603.7e).
  * `:source_object_id`, `:source_entity_id`, `:source_name`, `:line`, `:text` —
    provenance and display text of the creating source (CR 603.7d).
  * `:event`, `:filter`, `:targets`, `:effect` — trigger matcher, predicate,
    target specifications, and IR effect payload.
  * `:tracked_object_ids` — specific object IDs tracked by the creating effect
    (e.g. "when that creature dies this turn" or "return the exiled card").
  * `:x_value` — optional `X` carried over from the creating spell or ability.
  * `:min_turn` — earliest turn number on which a step-based trigger may fire or
    expire.
  * `:once?` — whether to remove the registration after firing once (CR 603.7b).
  * `:expires` — `:end_of_turn` or `:never`.
  """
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
