defmodule Preme.Triggers.Observer do
  @moduledoc """
  Source identity and last-known-information policy for triggered abilities
  discovered on game objects (CR 603.3a, CR 603.10), called by
  `Preme.Triggers.Source`.

  Identity is always read from the active observation pass (`:before`, `:after`,
  `:state`, or `:deferred`), while checking whether that controller has left the
  game (CR 800.4a) happens separately against the live board. Delayed triggers
  already carry a fixed controller from creation (CR 603.7e) and bypass this
  module.
  """

  @typedoc """
  Which board snapshot is being scanned for triggering abilities:

    * `:before` — pre-event CR 603.10a look-back pass for leaves-the-battlefield triggers.
    * `:after` — post-event pass for standard triggers (CR 603.10).
    * `:state` — live-board pass for CR 603.8 state-triggered abilities.
    * `:deferred` — pre-payment CR 601.2c targeting snapshot.
  """
  @type observation :: :before | :after | :state | :deferred

  @typedoc "Minimal object fields needed to build source identity."
  @type object_facts :: %{
          required(:entity_id) => integer(),
          required(:zone) => term(),
          required(:owner_id) => term(),
          optional(atom()) => term()
        }

  @typedoc "Minimal computed characteristics fields needed to build source identity."
  @type characteristics :: %{
          required(:controller_id) => term(),
          required(:name) => String.t(),
          optional(atom()) => term()
        }

  @typedoc "Trigger source provenance and effective controller (CR 603.3a)."
  @type identity :: %{
          source_object_id: integer(),
          source_entity_id: integer(),
          source_name: String.t(),
          source_zone: term(),
          controller_id: term()
        }

  @doc """
  Builds source provenance and effective `controller_id` from the observed object
  and its computed characteristics (CR 603.3a).

  For `:deferred` target-selection snapshots, keeps `chars.controller_id` as
  recorded at target selection; for all other passes, falls back to the object's
  owner when `chars.controller_id` is `nil` (CR 109.4).
  """
  @spec identify(observation(), integer(), object_facts(), characteristics()) :: identity()
  def identify(pass, object_id, object, chars) do
    %{
      source_object_id: object_id,
      source_entity_id: object.entity_id,
      source_zone: object.zone,
      source_name: chars.name,
      controller_id:
        if(pass == :deferred,
          do: chars.controller_id,
          else: chars.controller_id || object.owner_id
        )
    }
  end

  @doc """
  Decides how source last-known information should be obtained for `pass` given
  any already-recorded `state.lki` entry.

  Returns `:none` when no snapshot is needed (`:state`, or `:after` with no
  existing LKI record), `{:recorded, record}` to reuse an existing snapshot, or
  `:capture` when the caller must capture LKI (including combat participation)
  from the same observation snapshot (`:deferred`, or `:before` without a prior
  record).
  """
  @spec last_known(observation(), term()) :: :capture | :none | {:recorded, term()}
  def last_known(:state, _), do: :none
  def last_known(:deferred, _), do: :capture
  def last_known(_, record) when not is_nil(record), do: {:recorded, record}
  def last_known(:before, nil), do: :capture
  def last_known(:after, nil), do: :none
end
