defmodule Preme.Triggers.Discard do
  @moduledoc "CR 701.8 and 702.29. One card discarded, including as a cycling cost."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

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
