defmodule Preme.LKI do
  @moduledoc """
  Last-known information snapshot of an object at the moment it left a zone
  (CR 400.7a, CR 608.2h, CR 704.8).

  Captures the object's **computed** `%Preme.Characteristics{}` (including its
  effective layer-2 `controller_id`), physical status, counters, damage, combat
  participation (`attacking?` / `blocking?`), zone-scoped metadata, Layer 1a
  `copy_base`, choices, linked exiled IDs, and echo control-acquisition history
  so triggers, resolving abilities, and projection can inspect the object as it
  last existed in its prior zone.

  Stored in `state.lki` keyed by the departed `object_id` and pruned by
  `Preme.GameState.prune_lki/1` once no longer referenced.
  """

  alias Preme.CardDefinition
  alias Preme.Characteristics
  alias Preme.GameObject
  alias Preme.GameState
  alias Preme.Player
  alias Preme.Zones

  @typedoc """
  Snapshot of a departed `%Preme.GameObject{}` paired with its pre-departure
  computed `%Preme.Characteristics{}` and combat participation flags.
  """
  @type t :: %__MODULE__{
          object_id: GameObject.object_id(),
          entity_id: GameObject.entity_id() | nil,
          kind: GameObject.kind(),
          definition_id: String.t() | nil,
          owner_id: Player.id(),
          controller_id: Player.id(),
          zone: Zones.zone_key(),
          base: CardDefinition.t() | nil,
          copy_base: CardDefinition.t() | nil,
          stack_data: map() | nil,
          attached_to: GameObject.object_id() | {:player, Player.id()} | nil,
          tapped?: boolean(),
          controlled_since_turn_start: Player.id() | nil,
          damage_marked: non_neg_integer(),
          counters: %{optional(String.t()) => pos_integer()},
          timestamp: pos_integer(),
          entered_turn: non_neg_integer(),
          kicked?: boolean(),
          bestowed?: boolean(),
          face_down?: boolean(),
          face_down_kind: GameObject.face_down_kind(),
          active_face: 1 | 2 | :both,
          meta: GameObject.Meta.t(),
          choices: map(),
          chosen_modes: map(),
          linked_exiled_ids: [GameObject.object_id()],
          control_acquired_at_upkeep: %{optional(Player.id()) => non_neg_integer()},
          attacking?: boolean(),
          blocking?: boolean(),
          characteristics: Characteristics.t()
        }

  @enforce_keys [:object_id, :owner_id, :controller_id, :zone, :timestamp, :characteristics]
  defstruct [
    :object_id,
    :entity_id,
    :definition_id,
    :owner_id,
    :controller_id,
    :zone,
    :base,
    :copy_base,
    :stack_data,
    :attached_to,
    :timestamp,
    :characteristics,
    kind: :card,
    tapped?: false,
    controlled_since_turn_start: nil,
    damage_marked: 0,
    counters: %{},
    entered_turn: 0,
    kicked?: false,
    bestowed?: false,
    face_down?: false,
    face_down_kind: nil,
    active_face: 1,
    meta: %GameObject.Meta{},
    choices: %{},
    chosen_modes: %{},
    linked_exiled_ids: [],
    control_acquired_at_upkeep: %{},
    attacking?: false,
    blocking?: false
  ]

  @doc """
  Captures a last-known information snapshot for `object_id` from live `state`.

  Fetches the `%Preme.GameObject{}`, computes its effective
  `%Preme.Characteristics{}` via `Preme.Characteristics.get!/2`, and records
  whether it is currently attacking or blocking in `state.combat`. Raises
  `KeyError` if `object_id` is absent from `state.objects`.
  """
  @spec capture(GameState.t(), GameObject.object_id()) :: t()
  def capture(%GameState{} = state, object_id) do
    obj = Map.fetch!(state.objects, object_id)
    chars = Characteristics.get!(state, object_id)
    attacking? = attacking_in_state?(state, object_id)
    blocking? = blocking_in_state?(state, object_id)
    from_object(obj, chars, attacking?: attacking?, blocking?: blocking?)
  end

  @doc "Returns `true` if `oid` is currently declared as an attacker in `state.combat`."
  @spec attacking_in_state?(GameState.t(), GameObject.object_id()) :: boolean()
  def attacking_in_state?(%GameState{combat: %Preme.CombatState{attackers: attackers}}, oid)
      when is_map(attackers) do
    Map.has_key?(attackers, oid)
  end

  def attacking_in_state?(_state, _oid), do: false

  @doc "Returns `true` if `oid` is currently declared as a blocker in `state.combat`."
  @spec blocking_in_state?(GameState.t(), GameObject.object_id()) :: boolean()
  def blocking_in_state?(%GameState{combat: %Preme.CombatState{blockers: blockers}}, oid)
      when is_map(blockers) do
    Map.has_key?(blockers, oid)
  end

  def blocking_in_state?(_state, _oid), do: false

  @doc """
  Builds an `%Preme.LKI{}` from an already-fetched `%Preme.GameObject{}` and
  its precomputed `%Preme.Characteristics{}`.

  Records `chars.controller_id` (the effective layer-2 controller rather than
  raw `obj.controller_id`) and mirrors `obj.meta.copy_base` and
  `obj.meta.face_down_kind` onto the top-level snapshot fields alongside
  `meta`.

  ## Options

    * `:attacking?` - whether the object was attacking (defaults to `false`)
    * `:blocking?` - whether the object was blocking (defaults to `false`)
  """
  @spec from_object(GameObject.t(), Characteristics.t(), keyword()) :: t()
  def from_object(%GameObject{} = obj, %Characteristics{} = chars, opts \\ []) do
    %__MODULE__{
      object_id: obj.object_id,
      entity_id: obj.entity_id,
      kind: obj.kind,
      definition_id: obj.definition_id,
      owner_id: obj.owner_id,
      controller_id: chars.controller_id,
      zone: obj.zone,
      base: obj.base,
      copy_base: obj.meta.copy_base,
      stack_data: obj.stack_data,
      attached_to: obj.attached_to,
      tapped?: obj.tapped?,
      controlled_since_turn_start: obj.controlled_since_turn_start,
      damage_marked: obj.damage_marked,
      counters: obj.counters,
      timestamp: obj.timestamp,
      entered_turn: obj.entered_turn,
      kicked?: obj.kicked?,
      bestowed?: obj.bestowed?,
      face_down?: obj.face_down?,
      face_down_kind: obj.meta.face_down_kind,
      active_face: obj.active_face,
      meta: obj.meta,
      choices: obj.choices,
      chosen_modes: obj.chosen_modes || %{},
      linked_exiled_ids: obj.linked_exiled_ids || [],
      control_acquired_at_upkeep: obj.control_acquired_at_upkeep || %{},
      attacking?: Keyword.get(opts, :attacking?, false),
      blocking?: Keyword.get(opts, :blocking?, false),
      characteristics: chars
    }
  end

  @doc """
  Returns the effective base `%Preme.CardDefinition{}` for `lki`, honoring
  Layer 1a `:enter_as_copy` overrides (`copy_base`) on face-up battlefield
  permanents (CR 613.2a, CR 707.2–707.3).
  """
  @spec effective_copy_base(t()) :: CardDefinition.t() | nil
  def effective_copy_base(%__MODULE__{} = lki),
    do: GameObject.effective_copy_base(lki, lki.copy_base)
end
