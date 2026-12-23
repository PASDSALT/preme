defmodule Preme.Triggers.Permanents do
  @moduledoc """
  Object entry and state-transition trigger domain (CR 603.6a, CR 701.21,
  CR 701.44, CR 708.8, CR 702.170c).

  Registered in `Preme.Triggers.Definition` and invoked by
  `Preme.Triggers.Occurrences.select/3` to extract `{subject_ref, event}` pairs
  for battlefield entries (zone changes and token creation), tap/untap status
  changes, completed explores, turning face up, and cards becoming plotted in
  exile.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  @doc """
  Extracts object-transition trigger occurrences for `matcher` from `event`.

  Supports `:enters_battlefield` (`Preme.Events.MoveZone` and
  `Preme.Events.CreateToken`, narrowing each token occurrence's `object_ids` to
  the single token), `:becomes_tapped`, `:becomes_untapped`, `:explores`,
  `:turned_face_up`, and `:became_plotted`.
  """
  # CR 603.6a: Enters the battlefield via a zone change from another zone.
  def extract_subjects(
        :enters_battlefield,
        %Events.MoveZone{from: from, to: :battlefield, new_object_id: new_oid} = event,
        _scan_state
      )
      when from != :battlefield and not is_nil(new_oid) do
    [{{:object, new_oid}, event}]
  end

  # CR 603.6a / CR 111.6: Each created token produces its own entry occurrence.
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
