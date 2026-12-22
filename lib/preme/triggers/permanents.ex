defmodule Preme.Triggers.Permanents do
  @moduledoc "Observe entry, tap transitions and changes to individual objects."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  # CR 603.6a: Enters the battlefield.
  def extract_subjects(
        :enters_battlefield,
        %Events.MoveZone{from: from, to: :battlefield, new_object_id: new_oid} = event,
        _scan_state
      )
      when from != :battlefield and not is_nil(new_oid) do
    [{{:object, new_oid}, event}]
  end

  def extract_subjects(
        :enters_battlefield,
        %Events.CreateToken{object_ids: oids} = event,
        _scan_state
      )
      when oids != [] do
    Enum.map(oids, fn oid ->
      {{:object, oid}, %{event | object_ids: [oid]}}
    end)
  end

  # CR 701.21a: Permanent becomes tapped (only when transitioning untapped -> tapped).
  def extract_subjects(
        :becomes_tapped,
        %Events.TapPermanent{changed?: true, object_id: oid} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 701.21b: Permanent becomes untapped (only when transitioning tapped -> untapped).
  def extract_subjects(
        :becomes_untapped,
        %Events.UntapPermanent{changed?: true, object_id: oid} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 701.44b–c: Permanent completes exploring.
  def extract_subjects(
        :explores,
        %Events.ExploreCompleted{object_id: oid} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 708.8: Permanent is turned face up.
  def extract_subjects(
        :turned_face_up,
        %Events.TurnedFaceUp{object_id: oid} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  # CR 702.170c: Card becomes plotted in exile.
  def extract_subjects(
        :became_plotted,
        %Events.BecamePlotted{object_id: oid} = event,
        _scan_state
      )
      when not is_nil(oid) do
    [{{:object, oid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
