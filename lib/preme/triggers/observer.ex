defmodule Preme.Triggers.Observer do
  @moduledoc """
  Source identity for triggers discovered on objects (CR 603.3a, 603.10).
  Read identity from the observation pass. Check for a departed controller
  separately on the live board. Delayed triggers already carry a controller.
  """

  @type observation :: :before | :after | :state | :deferred
  @type object_facts :: %{
          required(:entity_id) => integer(),
          required(:zone) => term(),
          required(:owner_id) => term(),
          optional(atom()) => term()
        }
  @type characteristics :: %{
          required(:controller_id) => term(),
          required(:name) => String.t(),
          optional(atom()) => term()
        }
  @type identity :: %{
          source_object_id: integer(),
          source_entity_id: integer(),
          source_name: String.t(),
          source_zone: term(),
          controller_id: term()
        }

  @doc "Deferred targeting keeps the controller recorded at target selection."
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

  @doc "When capture is required, use the object and combat status from the same observation."
  @spec last_known(observation(), term()) :: :capture | :none | {:recorded, term()}
  def last_known(:state, _), do: :none
  def last_known(:deferred, _), do: :capture
  def last_known(_, record) when not is_nil(record), do: {:recorded, record}
  def last_known(:before, nil), do: :capture
  def last_known(:after, nil), do: :none
end
