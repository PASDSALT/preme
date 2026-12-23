defmodule Preme.Triggers.PlayerActions do
  @moduledoc """
  Player-action and turn-step trigger domain (CR 119, CR 121, CR 503–513,
  CR 701.16, CR 702.143).

  Registered in `Preme.Triggers.Definition` and invoked by
  `Preme.Triggers.Occurrences.select/3` to extract `{{:player, player_id}, event}`
  occurrences for life changes, card draws, step boundaries, foretell special
  actions, and investigate actions.
  """
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  @doc """
  Extracts player-action and step-boundary trigger occurrences for `matcher`
  from `event` using `scan_state`.

  Supports `:life_gained`, `:life_lost`, `:draws_card`, `{:nth_card_drawn, n}`,
  `{:step_begins, step}`, `:foretold`, and `:investigate`. Every clause emits
  a `{:player, player_id}` subject (for `{:step_begins, step}`, the active
  player in `scan_state`).
  """
  # CR 119.9 / CR 702.15e: Life gained (strictly positive life-change event).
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

  # CR 121.1 / CR 603.2: "Whenever you draw your second card each turn" — matches
  # the draw bringing the player's turn total to `n` (including earlier draws).
  def extract_subjects(
        {:nth_card_drawn, n},
        %Events.DrawCard{player_id: pid, draw_number: n, failed?: false} = event,
        _scan_state
      ) do
    [{{:player, pid}, event}]
  end

  # CR 503.1a / CR 504.1 / CR 507.1 / CR 513.1a: Beginning of upkeep, draw, combat, or end step.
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
