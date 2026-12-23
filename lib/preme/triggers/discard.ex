defmodule Preme.Triggers.Discard do
  @moduledoc """
  Discard and cycling trigger domain (CR 701.8, CR 702.29).

  Registered in `Preme.Triggers.Definition` and invoked by
  `Preme.Triggers.Occurrences.select/3` for `Preme.Events.DiscardCard` and
  `Preme.Events.CardCycled` events. When an ability watches both via
  `{:any_of, [:discards_card, :cycled]}`, `Preme.Triggers.Definition.predicates/1`
  drops `:cycled` so discarding as a cycling cost counts as one occurrence.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  @doc """
  Extracts discard or cycling trigger occurrences for `matcher` from `event`.

  Supports `:discards_card` (`Preme.Events.DiscardCard`) and `:cycled`
  (`Preme.Events.CardCycled`, including typecycling per CR 702.29c), emitting
  `{{:player, player_id}, event}` for `Preme.Triggers.Subjects` to filter and
  remap to the discarded card object when present.
  """
  # CR 701.8a: Player discards a card.
  def extract_subjects(
        :discards_card,
        %Events.DiscardCard{player_id: pid} = event,
        _scan_state
      )
      when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 702.29a/c: Player cycles a card (including typecycling).
  def extract_subjects(
        :cycled,
        %Events.CardCycled{player_id: pid} = event,
        _scan_state
      )
      when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
