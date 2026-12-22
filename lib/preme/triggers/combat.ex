defmodule Preme.Triggers.Combat do
  @moduledoc "CR 508 and 509. A declaration can name individual combatants or ordered pairs."
  use Preme.Templates.ClauseRecorder, functions: [:extract_subjects]
  alias Preme.Events

  # CR 508.3a: Declared as an attacker (narrowed per attacker).
  def extract_subjects(
        :attacks,
        %Events.DeclareAttackers{attackers: attackers} = event,
        _scan_state
      )
      when is_map(attackers) and map_size(attackers) > 0 do
    attackers
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn oid ->
      {{:object, oid}, %{event | attackers: %{oid => Map.fetch!(attackers, oid)}}}
    end)
  end

  # CR 702.83a / CR 506.5: Sole declared attacker ("attacks alone").
  def extract_subjects(
        :attacks_alone,
        %Events.DeclareAttackers{attackers: attackers} = event,
        _scan_state
      )
      when is_map(attackers) and map_size(attackers) == 1 do
    [{oid, defender}] = Map.to_list(attackers)
    [{{:object, oid}, %{event | attackers: %{oid => defender}}}]
  end

  # CR 509.3a: Declared as a blocker (once per blocker).
  def extract_subjects(
        :blocks,
        %Events.DeclareBlockers{blockers: blockers} = event,
        _scan_state
      )
      when is_map(blockers) and map_size(blockers) > 0 do
    blockers
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn bid -> {{:object, bid}, event} end)
  end

  # CR 509.3c: Becomes blocked (once per blocked attacker regardless of blocker count).
  def extract_subjects(
        :becomes_blocked,
        %Events.DeclareBlockers{blockers: blockers} = event,
        _scan_state
      )
      when is_map(blockers) and map_size(blockers) > 0 do
    blockers
    |> Map.values()
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(fn aid -> {{:object, aid}, event} end)
  end

  # CR 509.3b: Blocks a specific creature (once per `{blocker, attacker}` pair).
  def extract_subjects(
        :blocks_creature,
        %Events.DeclareBlockers{blockers: blockers} = event,
        _scan_state
      )
      when is_map(blockers) and map_size(blockers) > 0 do
    for {bid, aids} <- Enum.sort_by(blockers, &elem(&1, 0)),
        aid <- Enum.sort(List.wrap(aids)) do
      {{:combat_pair, bid, aid}, event}
    end
  end

  # CR 509.3d: Becomes blocked by a specific creature (once per `{attacker, blocker}` pair).
  def extract_subjects(
        :becomes_blocked_by,
        %Events.DeclareBlockers{blockers: blockers} = event,
        _scan_state
      )
      when is_map(blockers) and map_size(blockers) > 0 do
    for {bid, aids} <- blockers,
        aid <- List.wrap(aids) do
      {aid, bid}
    end
    |> Enum.sort()
    |> Enum.map(fn {aid, bid} -> {{:combat_pair, aid, bid}, event} end)
  end

  # CR 508.3a: "Whenever you attack with N or more creatures" (fires once per combat).
  def extract_subjects(
        {:attacks_with_count, n},
        %Events.DeclareAttackers{player_id: pid, attackers: attackers} = event,
        _scan_state
      )
      when is_integer(n) and is_map(attackers) and map_size(attackers) >= n do
    [{{:player, pid}, event}]
  end

  def extract_subjects(_, _, _), do: []
end
