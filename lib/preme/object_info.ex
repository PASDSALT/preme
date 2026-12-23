defmodule Preme.ObjectInfo do
  @moduledoc """
  Information about a particular object (CR 113.7a, 400.7, 608.2h).
  A zone change allocates a new id. Never chase the entity to its next zone.
  A live id may identify a spell or card as well as a permanent. Only a
  battlefield object can have a host. A phased-out id is absent from both
  indexes. Missing information returns nil, leaving defaults to the caller.

  Pass the working characteristics map during layer calculation. A missing
  live entry then uses the object's base without re-entering layers.
  """
  alias Preme.Characteristics
  alias Preme.Layers

  def records(state), do: state.lki
  def record(state, id), do: Map.get(state.lki, id)

  # Unique modes belong to the same object across pending abilities, even
  # when the player chooses a mode after its departure.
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

  def name(state, id, working) do
    case characteristics(state, id, working) do
      %{name: name} -> name
      _ -> nil
    end
  end

  def controller(state, id, working) do
    case characteristics(state, id, working) do
      %{controller_id: player} -> player
      _ -> nil
    end
  end

  def fetch(state, id), do: Map.get(state.objects, id) || record(state, id)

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

  def attached_to(state, id) do
    case fetch(state, id) do
      %{zone: :battlefield, attached_to: host} -> host
      _ -> nil
    end
  end

  def host_id(state, id) do
    case attached_to(state, id) do
      host when is_integer(host) -> host
      _ -> nil
    end
  end

  def choices(state, id), do: field(state, id, :choices)
  def counters(state, id), do: field(state, id, :counters)
  def entity_id(state, id), do: field(state, id, :entity_id)

  defp field(state, id, key) do
    case fetch(state, id) do
      nil -> nil
      obj -> Map.get(obj, key)
    end
  end
end
