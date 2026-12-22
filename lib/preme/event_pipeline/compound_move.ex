defmodule Preme.EventPipeline.CompoundMove do
  @moduledoc """
  Single owner for constructing the default `%Preme.Events.MoveZone{}` for
  compound zone-changing events (`PlayLand`, `DestroyPermanent`, `DiscardCard`,
  `CounterStackObject`, `SurveilCompleted`, and `DrawCard`).

  Shared by Stage 1 lowering (`Preme.Replacements`) and Stage 2 execution
  (`Preme.EventPipeline`) so compound-event zone moves never drift.
  """

  alias Preme.Events

  @spec for_play_land(Events.PlayLand.t()) :: Events.MoveZone.t()
  def for_play_land(%Events.PlayLand{player_id: pid, object_id: oid, active_face: face}) do
    %Events.MoveZone{
      object_id: oid,
      to: :battlefield,
      controller_id: pid,
      reason: :play_land,
      position: :bottom,
      meta: %{active_face: face || 1}
    }
  end

  @spec for_destroy(Events.DestroyPermanent.t(), term()) :: Events.MoveZone.t()
  def for_destroy(%Events.DestroyPermanent{object_id: oid, reason: reason}, owner_id) do
    %Events.MoveZone{
      object_id: oid,
      to: {:graveyard, owner_id},
      controller_id: owner_id,
      reason: reason || :destroy,
      position: :top
    }
  end

  @spec for_discard(Events.DiscardCard.t()) :: Events.MoveZone.t()
  def for_discard(%Events.DiscardCard{
        player_id: pid,
        object_id: oid,
        reason: reason,
        caused_by_controller_id: caused_by
      }) do
    %Events.MoveZone{
      object_id: oid,
      to: {:graveyard, pid},
      controller_id: pid,
      reason: reason || :discard,
      position: :top,
      discard?: true,
      caused_by_controller_id: caused_by
    }
  end

  @spec for_counter(Events.CounterStackObject.t(), term()) :: Events.MoveZone.t()
  def for_counter(%Events.CounterStackObject{move: %Events.MoveZone{} = move}, _owner_id),
    do: move

  def for_counter(%Events.CounterStackObject{object_id: oid}, owner_id) do
    %Events.MoveZone{
      object_id: oid,
      to: {:graveyard, owner_id},
      controller_id: owner_id,
      reason: :countered,
      position: :top
    }
  end

  @spec for_surveil(term(), pos_integer()) :: Events.MoveZone.t()
  def for_surveil(player_id, object_id) do
    %Events.MoveZone{
      object_id: object_id,
      to: {:graveyard, player_id},
      controller_id: player_id,
      reason: :surveil,
      position: :top
    }
  end

  @spec for_draw(term(), pos_integer()) :: Events.MoveZone.t()
  def for_draw(player_id, object_id) do
    %Events.MoveZone{
      object_id: object_id,
      to: {:hand, player_id},
      controller_id: player_id,
      reason: :draw,
      position: :bottom
    }
  end
end
