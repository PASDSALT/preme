defmodule Preme.EventPipeline.CompoundMove do
  @moduledoc """
  Single owner for constructing the default `%Preme.Events.MoveZone{}` implied
  by compound zone-changing events (`PlayLand`, `DestroyPermanent`,
  `DiscardCard`, `CounterStackObject`, `SurveilCompleted`, and `DrawCard`).

  Shared by Stage 1 replacement lowering (`Preme.Replacements`) and Stage 2
  execution (`Preme.EventPipeline`) so both stages evaluate identical default
  zone transitions.
  """

  alias Preme.Events

  @doc """
  Builds the default `:battlefield` move (`reason: :play_land`,
  `position: :bottom`) for a `%Preme.Events.PlayLand{}` event, recording the
  selected face (defaulting to face `1`) in `meta` (CR 305.1).
  """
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

  @doc """
  Builds the default `{:graveyard, owner_id}` move (`position: :top`,
  defaulting `reason` to `:destroy`) for a `%Preme.Events.DestroyPermanent{}`
  event (CR 701.8a).
  """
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

  @doc """
  Builds the default `{:graveyard, player_id}` move (`position: :top`,
  `discard?: true`, defaulting `reason` to `:discard`) for a
  `%Preme.Events.DiscardCard{}` event, preserving `caused_by_controller_id`
  (CR 701.9a).
  """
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

  @doc """
  Returns the pre-populated `%Preme.Events.MoveZone{}` on `event.move` when
  present, or builds the default `{:graveyard, owner_id}` move
  (`reason: :countered`, `position: :top`) for countering a spell (CR 701.6a).
  """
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

  @doc """
  Builds the default `{:graveyard, player_id}` move (`reason: :surveil`,
  `position: :top`) for a card moved to the graveyard during surveil
  (CR 701.25a).
  """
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

  @doc """
  Builds the default `{:hand, player_id}` move (`reason: :draw`,
  `position: :bottom`) for the top card drawn from `player_id`'s library
  (CR 121.1).
  """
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
