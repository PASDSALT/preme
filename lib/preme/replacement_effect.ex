defmodule Preme.ReplacementEffect do
  @moduledoc """
  A floating replacement or prevention effect created by a resolving spell or
  ability (CR 614.1, CR 615.1), such as "If that creature would die this turn,
  exile it instead" or "Prevent all combat damage that would be dealt to it this
  turn".

  Patterns and modifications are represented strictly as closed data terms
  (never function callbacks) so game state and paused replacement plans remain
  pure and serializable.

  ## Lifecycle and invariants

  - Effects are registered via `Preme.Events.RegisterReplacementEffect`, which
    assigns `id`, `timestamp`, and resolved `duration`.
  - Objects targeted by a one-shot or object-scoped effect are locked at
    creation in `affected_object_ids` (CR 611.2c), and the effect ceases to
    apply to an object after it changes zones (CR 400.7).
  - Finite damage prevention shields track their remaining capacity in
    `remaining` and are decremented or removed via
    `Preme.Events.UpdatePreventionShield` (CR 615.7).
  - Regeneration shields are consumed by `Preme.Events.RegeneratePermanent`
    (CR 701.19a).
  - `:until_end_of_turn` effects expire during the cleanup step (CR 514.2).
  """

  alias Preme.ContinuousEffect
  alias Preme.GameObject
  alias Preme.Player

  @typedoc """
  A floating replacement or prevention effect stored on `Preme.GameState.replacement_effects`.

  - `:id` — Unique effect identifier assigned upon registration (`nil` before registration).
  - `:controller_id` — Player who controls the replacement or prevention effect.
  - `:source_object_id` / `:source_entity_id` / `:source_name` — Source object metadata for
    prompts, logs, and predicate evaluation.
  - `:line` / `:text` — Source ability line index and rules text used for prompt display and
    interchangeability checks.
  - `:kind` — `:replacement` (CR 614) or `:prevention` (CR 615).
  - `:timestamp` — Creation timestamp assigned upon registration (`nil` before registration).
  - `:duration` — Lifetime of the effect (defaults to `:until_end_of_turn`).
  - `:affected_object_ids` — `MapSet` of object IDs locked at creation (CR 611.2c), or `nil`
    when the pattern matches globally by predicate rather than locked objects.
  - `:pattern` — Closed data pattern matched by `Preme.Replacements`.
  - `:modification` — Closed data modification applied by `Preme.Replacements`.
  - `:remaining` — Remaining damage points on a finite prevention shield (CR 615.7), or `nil`
    when the effect is not capacity-limited.
  - `:one_shot?` — Metadata flag marking single-use shields such as regeneration.
  """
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
