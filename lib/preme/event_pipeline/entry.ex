defmodule Preme.EventPipeline.Entry do
  @moduledoc """
  Stage-local zone-entry legality check (CR 304.4, CR 307.4, CR 800.4b) for
  proposed moves onto `:battlefield` or `:stack`, delegating the pure decision
  to `Preme.ZoneEntry.decision/4`.

  Shared by Stage 1 replacement planning (`Preme.Replacements`) and Stage 2
  execution (`Preme.EventPipeline`) after owner-zone normalization
  (`Preme.ZoneEntry.owner_zone/2`), with each caller supplying a `lookup`
  function to read effective object characteristics at its stage.
  """
  alias Preme.{CardDefinition, Events, Player, ZoneEntry}

  @doc """
  Checks whether `event` moving `obj` to `:battlefield` or `:stack` is allowed,
  redirected to `{:graveyard, obj.owner_id}`, or suppressed (`:drop`).

  Moves targeting other zones are returned unchanged. For `:battlefield` entry,
  face-down moves report no card types (CR 708.2a), multi-face cards inspect
  the active entering face's base types, and single-face objects query
  `lookup.(obj.object_id)`.
  """
  def check(state, obj, %{to: to} = event, lookup) when to in [:battlefield, :stack] do
    controller = event.controller_id || obj.owner_id
    lost? = Player.lost?(state.players, controller)
    types = if to == :battlefield, do: entering_types(obj, event, lookup), else: []

    case ZoneEntry.decision(obj.zone, to, types, lost?) do
      :allow -> event
      :graveyard -> %{event | to: {:graveyard, obj.owner_id}}
      :drop -> :drop
    end
  end

  def check(_, _, event, _), do: event

  # CR 708.2a: Face-down permanents enter as nameless 2/2 creatures, never instants/sorceries.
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
