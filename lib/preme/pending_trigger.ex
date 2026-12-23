defmodule Preme.PendingTrigger do
  @moduledoc """
  A triggered ability instance that has triggered and is queued in
  `state.pending_triggers`, waiting to be placed onto `:stack` in APNAP order
  at the next CR 117.5 check (CR 603.2, CR 603.3).

  Built by `Preme.Triggers.Queue` and drained by `Preme.Triggers.flush_pending/3`.
  All fields hold pure, `:safe`-serializable data with zero closures: source and
  grantor provenance (`source_*`, `from_*`), normalized ability identity (`ability_id`,
  `line`, `text`, `event`, `filter`, `condition`, `targets`, `effect`, and modal
  metadata), and trigger-time snapshots (`triggering_*`, `event_object`, `trigger_attached_to`,
  `x_value`, `tracked_object_ids`).

  When a host leaves the battlefield, `trigger_attached_to` preserves its id
  for an attached source. An Aura may detach before it leaves (CR 704.5m).
  Other source facts come from `Preme.ObjectInfo` at the time of the query.

  CR 603.2 / CR 400.7: `event_object` captures the object named by the trigger event
  ("that creature") at queue time so its identity survives zone changes, together with
  whether the full unchosen ability's IR refers to that object (used by
  `Preme.Triggers.for_entity_id/1` to distinguish non-interchangeable triggers).
  `event_object` and `unique_modes` are each grouped into a map so the struct remains
  within BEAM's 32-key small-map layout (31 fields plus `:__struct__`).
  """

  alias Preme.GameObject
  alias Preme.IR.Op
  alias Preme.ModeSpec
  alias Preme.Player
  alias Preme.Zones

  @typedoc """
  Snapshot of the object named by the trigger event ("that creature", CR 603.2),
  captured at queue time so its physical `entity_id` survives zone changes (CR 400.7).

  * `:object_id` — object ID of the referenced event object, or `nil` when the event
    names no object.
  * `:entity_id` — physical `entity_id` resolved by `Preme.ObjectInfo.entity_id/2`,
    used by `Preme.Triggers.for_entity_id/1`.
  * `:refers?` — whether the full unchosen ability's IR refers to that event object.
  """
  @type event_object :: %{
          object_id: GameObject.object_id() | nil,
          entity_id: GameObject.entity_id() | nil,
          refers?: boolean()
        }

  @typedoc """
  Queued triggered ability instance awaiting APNAP stacking via
  `Preme.Triggers.flush_pending/3`.

  Carries unique trigger `id`, effective `controller_id` (CR 603.3a), source and
  ability-grantor provenance (`source_*`, `from_*`), normalized ability fields and
  modal-choice state (`modes`, `mode_count`, `allow_repeat_modes?`, `unique_modes`,
  `chosen_modes`, `mode_labels`, `mode_slots`), optional CR 603.4 intervening-`if`
  `condition`, trigger-time event, subject, player, host and X values, and
  `tracked_object_ids` forwarded from delayed triggers.
  """
  @type t :: %__MODULE__{
          id: pos_integer(),
          controller_id: Player.id(),
          source_object_id: GameObject.object_id() | nil,
          source_entity_id: GameObject.entity_id() | nil,
          source_zone: Zones.zone_key() | nil,
          source_name: String.t() | nil,
          ability_id: term(),
          line: pos_integer(),
          from_object_id: GameObject.object_id() | nil,
          from_entity_id: GameObject.entity_id() | nil,
          from_line: pos_integer() | nil,
          text: String.t() | nil,
          event: Op.trigger_event(),
          filter: term(),
          targets: [term()],
          effect: Op.t() | nil,
          modes: [ModeSpec.t()],
          mode_count: ModeSpec.mode_count() | nil,
          allow_repeat_modes?: boolean(),
          unique_modes: %{per_object?: boolean(), prior_chosen: MapSet.t(pos_integer())},
          chosen_modes: [pos_integer()],
          mode_labels: %{optional(pos_integer()) => String.t()},
          mode_slots: [%{mode_id: pos_integer(), slot_ids: [Preme.TargetSpec.slot_id()]}] | nil,
          condition: Op.cond_expr() | nil,
          triggering_event: term(),
          triggering_subject: {:object, GameObject.object_id()} | {:player, Player.id()} | nil,
          triggering_player_id: Player.id() | nil,
          event_object: event_object(),
          trigger_attached_to: integer() | nil,
          x_value: non_neg_integer() | nil,
          tracked_object_ids: [GameObject.object_id()]
        }

  @enforce_keys [:id, :controller_id, :ability_id, :line, :event]
  defstruct [
    :id,
    :controller_id,
    :source_object_id,
    :source_entity_id,
    :source_zone,
    :source_name,
    :ability_id,
    :line,
    :from_object_id,
    :from_entity_id,
    :from_line,
    :text,
    :event,
    :effect,
    :triggering_event,
    :triggering_subject,
    :triggering_player_id,
    :trigger_attached_to,
    :x_value,
    tracked_object_ids: [],
    event_object: %{object_id: nil, entity_id: nil, refers?: false},
    filter: :self,
    targets: [],
    modes: [],
    mode_count: nil,
    allow_repeat_modes?: false,
    unique_modes: %{per_object?: false, prior_chosen: MapSet.new()},
    chosen_modes: [],
    mode_labels: %{},
    mode_slots: nil,
    condition: nil
  ]
end
