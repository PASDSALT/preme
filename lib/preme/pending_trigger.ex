defmodule Preme.PendingTrigger do
  @moduledoc """
  A triggered ability instance that has triggered and is waiting to be put onto
  `:stack` in APNAP order at the next CR 117.5 check (CR 603.2, CR 603.3).

  Ported and slimmed from `Pie.PendingTrigger` (D16): pure `:safe`-serializable
  data carrying `source_entity_id`, `line`, and full normalized ability identity
  (`text`, `event`, `filter`, `condition`, `targets`, `effect`) with zero closures.

  CR 603.2 / CR 400.7: `event_object` records the object the trigger event names ("that
  creature"), captured when the trigger is queued so it survives the object leaving its
  zone, together with the ability's `entity_id` and whether the ability's IR refers to that
  object (the 2026-12-10 interchangeable-triggers rule). The three travel in one map so the
  trigger stays under Elixir's 32-struct-field limit.
  """

  alias Preme.GameObject
  alias Preme.IR.Op
  alias Preme.LKI
  alias Preme.ModeSpec
  alias Preme.Player
  alias Preme.Zones

  @typedoc """
  The object a trigger event names ("that creature", CR 603.2), captured when the trigger is
  queued so it survives the object leaving its zone (CR 400.7), with the ability's `entity_id`
  for the oracle adapter's `for` key and `refers?` recording whether the ability's IR refers to
  that object (the 2026-12-10 interchangeable-triggers rule).
  """
  @type event_object :: %{
          object_id: GameObject.object_id() | nil,
          entity_id: GameObject.entity_id() | nil,
          refers?: boolean()
        }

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
          source_lki: LKI.t() | nil,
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
    :source_lki,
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
