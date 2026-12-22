defmodule Preme.Triggers.PlayerActions do
  @moduledoc "Observe draws, life changes, investigations, foretell and step boundaries."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  # CR 119.9 / CR 702.15e: Life gained (strictly positive life-gain event).
  def extract_subjects(
        :life_gained,
        %Events.LifeChange{player_id: pid, delta: d} = event,
        _scan_state
      )
      when is_integer(d) and d > 0 do
    [{{:player, pid}, event}]
  end

  # CR 119.3 / CR 120.3a: Life lost (strictly negative life-change event).
  def extract_subjects(
        :life_lost,
        %Events.LifeChange{player_id: pid, delta: d} = event,
        _scan_state
      )
      when is_integer(d) and d < 0 do
    [{{:player, pid}, event}]
  end

  # CR 121.1: Any successful card draw.
  def extract_subjects(
        :draws_card,
        %Events.DrawCard{player_id: pid, failed?: false} = event,
        _scan_state
      )
      when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 121.1 / CR 603.2: "Whenever you draw your second card each turn" — the draw that
  # brings the player's count this turn to `n` (counting draws before the ability existed).
  def extract_subjects(
        {:nth_card_drawn, n},
        %Events.DrawCard{player_id: pid, draw_number: n, failed?: false} = event,
        _scan_state
      ) do
    [{{:player, pid}, event}]
  end

  # CR 503.1a / CR 507.1 / CR 513.1a: Beginning of upkeep / combat / end step.
  def extract_subjects(
        {:step_begins, step},
        %Events.StepChanged{step: step} = event,
        scan_state
      )
      when not is_nil(scan_state.active_player_id) do
    [{{:player, scan_state.active_player_id}, event}]
  end

  # CR 702.143c: Player foretells a card via the special action.
  def extract_subjects(
        :foretold,
        %Events.CardForetold{player_id: pid} = event,
        _scan_state
      )
      when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  # CR 701.16a: Player investigates.
  def extract_subjects(
        :investigate,
        %Events.Investigate{player_id: pid} = event,
        _scan_state
      )
      when not is_nil(pid) do
    [{{:player, pid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
