defmodule Preme.ObjectInfo do
  @moduledoc """
  Information about a particular object (CR 113.7a, 400.7, 608.2h).
  A zone change allocates a new id. Never chase the entity to its next zone.
  A live id may identify a spell or card as well as a permanent. Only a
  battlefield object can have a host. A phased-out id is absent from both
  indexes. Missing information returns `nil`, leaving defaults to the caller.

  Pass the working characteristics map during layer calculation. A missing
  live entry then uses the object's base without re-entering layers.
  """
  alias Preme.Characteristics
  alias Preme.Layers

  @doc """
  Returns all departure records keyed by object id for enumeration and layer cache comparisons.
  """
  def records(state), do: state.lki

  @doc """
  Returns the departure record for `id`, or `nil` if none was captured or retained.
  """
  def record(state, id), do: Map.get(state.lki, id)

  @doc """
  Adds `ids` to the modes already chosen for `ability` on this object.
  Pending triggers share these choices even if the object leaves before
  the player chooses. Returns the unchanged state if the object is unknown.
  """
  def record_modes(state, id, ability, ids) do
    case fetch(state, id) do
      nil ->
        state

      obj ->
        modes =
          Map.update(
            obj.chosen_modes || %{},
            ability,
            MapSet.new(ids),
            &MapSet.union(&1, MapSet.new(ids))
          )

        updated = %{obj | chosen_modes: modes}

        if is_struct(obj, Preme.GameObject) do
          %{state | objects: Map.put(state.objects, id, updated)}
        else
          %{state | lki: Map.put(state.lki, id, updated)}
        end
    end
  end

  @doc """
  Returns the effective name from `characteristics/3`, or `nil` if unavailable.
  """
  def name(state, id, working) do
    case characteristics(state, id, working) do
      %{name: name} -> name
      _ -> nil
    end
  end

  @doc """
  Returns the effective controller id from `characteristics/3`, or `nil` if unavailable.
  """
  def controller(state, id, working) do
    case characteristics(state, id, working) do
      %{controller_id: player} -> player
      _ -> nil
    end
  end

  @doc """
  Returns the live `Preme.GameObject` or its `Preme.LKI` record after departure.
  Returns `nil` for unknown and phased-out ids. A card that has returned to
  the same zone has a different object id (CR 400.7).
  """
  def fetch(state, id), do: Map.get(state.objects, id) || record(state, id)

  @doc """
  Returns the computed characteristics for `id` (CR 608.2h), or `nil` if unavailable.

  A supplied working map takes precedence. For a live object missing from
  that map, uses `Preme.Layers.fast_characteristics/1` to avoid re-entering
  layer calculation. With no working map, uses `Preme.Characteristics.get/2`.
  A departure record supplies the characteristics captured before the move.
  """
  def characteristics(state, id, working \\ nil) do
    case working do
      %{^id => chars} ->
        chars

      _ ->
        case fetch(state, id) do
          nil ->
            nil

          %{characteristics: chars} ->
            chars

          obj when is_map(working) ->
            Layers.fast_characteristics(obj)

          _ ->
            case Characteristics.get(state, id) do
              {:ok, chars} -> chars
              _ -> nil
            end
        end
    end
  end

  @doc """
  Returns the object id or player reference this permanent is attached to,
  using its final battlefield attachment after departure. Returns `nil` for
  an unattached permanent or an object outside the battlefield.
  """
  def attached_to(state, id) do
    case fetch(state, id) do
      %{zone: :battlefield, attached_to: host} -> host
      _ -> nil
    end
  end

  @doc """
  Returns the attached object id, or `nil` for a player attachment or no object host.
  """
  def host_id(state, id) do
    case attached_to(state, id) do
      host when is_integer(host) -> host
      _ -> nil
    end
  end

  @doc """
  Returns the choices saved on the live or departed object, before any resolution overrides.
  """
  def choices(state, id), do: field(state, id, :choices)

  @doc """
  Returns the counter map on the live or departed object, or `nil` if unavailable.
  """
  def counters(state, id), do: field(state, id, :counters)

  @doc """
  Returns the physical entity id for the live or departed object, or `nil` if unavailable.
  """
  def entity_id(state, id), do: field(state, id, :entity_id)

  defp field(state, id, key) do
    case fetch(state, id) do
      nil -> nil
      obj -> Map.get(obj, key)
    end
  end
end
