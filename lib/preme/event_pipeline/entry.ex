defmodule Preme.EventPipeline.Entry do
  @moduledoc "Read entry facts at the current stage, after owner normalization."
  alias Preme.{CardDefinition, Events, Player, ZoneEntry}

  def check(state, obj, %{to: to} = event, lookup) when to in [:battlefield, :stack] do
    controller = event.controller_id || obj.owner_id
    lost? = match?(%Player{lost?: true}, Map.get(state.players, controller))
    types = if to == :battlefield, do: entering_types(obj, event, lookup), else: []

    case ZoneEntry.decision(obj.zone, to, types, lost?) do
      :allow -> event
      :graveyard -> %{event | to: {:graveyard, obj.owner_id}}
      :drop -> :drop
    end
  end

  def check(_, _, event, _), do: event

  defp entering_types(_, %{meta: %{face_down?: true}}, _), do: []

  defp entering_types(%{base: %CardDefinition{faces: [_ | _]} = card}, event, _) do
    face = Events.MoveZone.meta(event, :active_face, 1)
    {base, _} = CardDefinition.effective_base(card, :battlefield, face || 1)
    base.types
  end

  defp entering_types(obj, _, lookup) do
    case lookup.(obj.object_id) do
      %{types: types} -> types
      _ -> []
    end
  end
end
